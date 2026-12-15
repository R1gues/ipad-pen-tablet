//! DXGI Desktop Duplication capture with fast BGRA-to-NV12 conversion.

use thiserror::Error;
use windows::core::Interface;
use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_UNKNOWN;
use windows::Win32::Graphics::Direct3D11::{
    D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext, ID3D11Texture2D, D3D11_CPU_ACCESS_READ,
    D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_MAPPED_SUBRESOURCE, D3D11_MAP_READ, D3D11_SDK_VERSION,
    D3D11_TEXTURE2D_DESC, D3D11_USAGE_STAGING,
};
use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_SAMPLE_DESC};
use windows::Win32::Graphics::Dxgi::{
    CreateDXGIFactory1, IDXGIFactory1, IDXGIOutput1, IDXGIOutputDuplication,
    DXGI_ERROR_ACCESS_LOST, DXGI_ERROR_WAIT_TIMEOUT, DXGI_OUTDUPL_FRAME_INFO,
};

use crate::input::windows_ink::MonitorRect;

/// Metadata for an available Windows display output.
#[derive(Debug, Clone)]
pub struct MonitorInfo {
    pub adapter_index: u32,
    pub output_index: u32,
    pub name: String,
    pub rect: MonitorRect,
}

/// Outcome of a single [`DxgiCapturer::capture_nv12`] poll.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureStatus {
    /// A fresh NV12 frame was written into the output buffer.
    FrameReady,
    /// No desktop pixels changed within the timeout.
    Timeout,
}

/// Errors returned by DXGI Desktop Duplication.
#[derive(Debug, Error)]
pub enum CaptureError {
    #[error("DXGI desktop duplication access lost (UAC/resolution change); recreate capturer")]
    AccessLost,

    #[error("requested monitor ({adapter_index}, {output_index}) not found")]
    MonitorNotFound {
        adapter_index: u32,
        output_index: u32,
    },

    #[error("Win32/DXGI error: {0}")]
    Windows(#[from] windows::core::Error),
}

/// Enumerates all active Windows monitors via DXGI.
pub fn enumerate_monitors() -> Result<Vec<MonitorInfo>, CaptureError> {
    // SAFETY: Standard DXGI factory creation and enumeration.
    unsafe {
        let factory: IDXGIFactory1 = CreateDXGIFactory1()?;
        let mut monitors = Vec::new();
        let mut adapter_index = 0u32;

        while let Ok(adapter) = factory.EnumAdapters1(adapter_index) {
            let mut output_index = 0u32;
            while let Ok(output) = adapter.EnumOutputs(output_index) {
                if let Ok(desc) = output.GetDesc() {
                    if desc.AttachedToDesktop.as_bool() {
                        let r = desc.DesktopCoordinates;
                        let name_len = desc
                            .DeviceName
                            .iter()
                            .position(|&c| c == 0)
                            .unwrap_or(desc.DeviceName.len());
                        let name = String::from_utf16_lossy(&desc.DeviceName[..name_len]);
                        monitors.push(MonitorInfo {
                            adapter_index,
                            output_index,
                            name,
                            rect: MonitorRect {
                                left: r.left,
                                top: r.top,
                                width: r.right - r.left,
                                height: r.bottom - r.top,
                            },
                        });
                    }
                }
                output_index += 1;
            }
            adapter_index += 1;
        }

        Ok(monitors)
    }
}

/// Captures a Windows monitor via DXGI Desktop Duplication and outputs NV12 frames.
pub struct DxgiCapturer {
    context: ID3D11DeviceContext,
    duplication: IDXGIOutputDuplication,
    staging: ID3D11Texture2D,
    /// Even-aligned output width (required for NV12 / H.264).
    pub width: u32,
    /// Even-aligned output height (required for NV12 / H.264).
    pub height: u32,
    /// Virtual desktop rectangle of the captured monitor.
    pub rect: MonitorRect,
}

impl DxgiCapturer {
    /// Creates a new DXGI Desktop Duplication session for the given adapter & output.
    pub fn new(adapter_index: u32, output_index: u32) -> Result<Self, CaptureError> {
        // SAFETY: Valid COM/DXGI/D3D11 initialization sequence.
        unsafe {
            let factory: IDXGIFactory1 = CreateDXGIFactory1()?;
            let adapter = factory.EnumAdapters1(adapter_index).map_err(|_| {
                CaptureError::MonitorNotFound {
                    adapter_index,
                    output_index,
                }
            })?;
            let output =
                adapter
                    .EnumOutputs(output_index)
                    .map_err(|_| CaptureError::MonitorNotFound {
                        adapter_index,
                        output_index,
                    })?;

            let desc = output.GetDesc()?;
            let r = desc.DesktopCoordinates;
            let raw_w = (r.right - r.left).max(2) as u32;
            let raw_h = (r.bottom - r.top).max(2) as u32;
            let width = raw_w & !1;
            let height = raw_h & !1;

            let mut device: Option<ID3D11Device> = None;
            let mut context: Option<ID3D11DeviceContext> = None;
            D3D11CreateDevice(
                &adapter,
                D3D_DRIVER_TYPE_UNKNOWN,
                None,
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut device),
                None,
                Some(&mut context),
            )?;

            let device =
                device.ok_or_else(|| CaptureError::Windows(windows::core::Error::from_win32()))?;
            let context =
                context.ok_or_else(|| CaptureError::Windows(windows::core::Error::from_win32()))?;

            let output1: IDXGIOutput1 = output.cast()?;
            let duplication = output1.DuplicateOutput(&device)?;

            let staging_desc = D3D11_TEXTURE2D_DESC {
                Width: raw_w,
                Height: raw_h,
                MipLevels: 1,
                ArraySize: 1,
                Format: DXGI_FORMAT_B8G8R8A8_UNORM,
                SampleDesc: DXGI_SAMPLE_DESC {
                    Count: 1,
                    Quality: 0,
                },
                Usage: D3D11_USAGE_STAGING,
                BindFlags: 0,
                CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                MiscFlags: 0,
            };

            let mut staging: Option<ID3D11Texture2D> = None;
            device.CreateTexture2D(&staging_desc, None, Some(&mut staging))?;
            let staging =
                staging.ok_or_else(|| CaptureError::Windows(windows::core::Error::from_win32()))?;

            Ok(Self {
                context,
                duplication,
                staging,
                width,
                height,
                rect: MonitorRect {
                    left: r.left,
                    top: r.top,
                    width: raw_w as i32,
                    height: raw_h as i32,
                },
            })
        }
    }

    /// Acquires the next desktop frame and converts it into NV12 inside `nv12_out`.
    pub fn capture_nv12(
        &mut self,
        timeout_ms: u32,
        nv12_out: &mut Vec<u8>,
    ) -> Result<CaptureStatus, CaptureError> {
        // SAFETY: Standard AcquireNextFrame -> CopyResource -> Map -> Unmap -> ReleaseFrame cycle.
        unsafe {
            let mut frame_info = DXGI_OUTDUPL_FRAME_INFO::default();
            let mut desktop_resource = None;

            let acquire_res = self.duplication.AcquireNextFrame(
                timeout_ms,
                &mut frame_info,
                &mut desktop_resource,
            );

            if let Err(err) = acquire_res {
                if err.code() == DXGI_ERROR_WAIT_TIMEOUT {
                    return Ok(CaptureStatus::Timeout);
                }
                if err.code() == DXGI_ERROR_ACCESS_LOST {
                    return Err(CaptureError::AccessLost);
                }
                return Err(CaptureError::Windows(err));
            }

            let copy_and_convert = (|| -> Result<(), CaptureError> {
                let resource = desktop_resource
                    .ok_or_else(|| CaptureError::Windows(windows::core::Error::from_win32()))?;
                let gpu_tex: ID3D11Texture2D = resource.cast()?;
                self.context.CopyResource(&self.staging, &gpu_tex);

                let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
                self.context
                    .Map(&self.staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped))?;

                let row_pitch = mapped.RowPitch as usize;
                let total_bytes = row_pitch * (self.height as usize);
                let bgra = std::slice::from_raw_parts(mapped.pData.cast::<u8>(), total_bytes);
                bgra_to_nv12(
                    bgra,
                    row_pitch,
                    self.width as usize,
                    self.height as usize,
                    nv12_out,
                );

                self.context.Unmap(&self.staging, 0);
                Ok(())
            })();

            let _ = self.duplication.ReleaseFrame();
            copy_and_convert?;
            Ok(CaptureStatus::FrameReady)
        }
    }
}

/// Converts a BGRA8888 image (with arbitrary `row_pitch`) into tightly packed NV12 (BT.601).
pub fn bgra_to_nv12(bgra: &[u8], row_pitch: usize, width: usize, height: usize, out: &mut Vec<u8>) {
    let y_plane_len = width * height;
    let uv_plane_len = y_plane_len / 2;
    out.resize(y_plane_len + uv_plane_len, 0);

    let (y_plane, uv_plane) = out.split_at_mut(y_plane_len);

    // Luma (Y) plane
    for y in 0..height {
        let src_row = &bgra[y * row_pitch..y * row_pitch + width * 4];
        let dst_row = &mut y_plane[y * width..(y + 1) * width];
        let (pixels, _) = src_row.as_chunks::<4>();
        for (dst, &[b, g, r, _]) in dst_row.iter_mut().zip(pixels) {
            let b = i32::from(b);
            let g = i32::from(g);
            let r = i32::from(r);
            let y_val = ((66 * r + 129 * g + 25 * b + 128) >> 8) + 16;
            *dst = y_val.clamp(0, 255) as u8;
        }
    }

    // Interleaved Chroma (UV) plane (2x2 subsampled)
    for y in (0..height).step_by(2) {
        let src_row0 = &bgra[y * row_pitch..y * row_pitch + width * 4];
        let src_row1 = &bgra[(y + 1) * row_pitch..(y + 1) * row_pitch + width * 4];
        let uv_row = &mut uv_plane[(y / 2) * width..(y / 2 + 1) * width];

        for x in (0..width).step_by(2) {
            let px0 = x * 4;
            let px1 = (x + 1) * 4;

            let b = (i32::from(src_row0[px0])
                + i32::from(src_row0[px1])
                + i32::from(src_row1[px0])
                + i32::from(src_row1[px1])
                + 2)
                >> 2;
            let g = (i32::from(src_row0[px0 + 1])
                + i32::from(src_row0[px1 + 1])
                + i32::from(src_row1[px0 + 1])
                + i32::from(src_row1[px1 + 1])
                + 2)
                >> 2;
            let r = (i32::from(src_row0[px0 + 2])
                + i32::from(src_row0[px1 + 2])
                + i32::from(src_row1[px0 + 2])
                + i32::from(src_row1[px1 + 2])
                + 2)
                >> 2;

            let u_val = ((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128;
            let v_val = ((112 * r - 94 * g - 18 * b + 128) >> 8) + 128;

            uv_row[x] = u_val.clamp(0, 255) as u8;
            uv_row[x + 1] = v_val.clamp(0, 255) as u8;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bgra_to_nv12_should_produce_expected_buffer_size() {
        let bgra = vec![255u8; 4 * 4 * 4];
        let mut nv12 = Vec::new();
        bgra_to_nv12(&bgra, 16, 4, 4, &mut nv12);
        assert_eq!(nv12.len(), 4 * 4 * 3 / 2);
        // White in BT.601 studio swing: Y ~ 235, U ~ 128, V ~ 128.
        assert_eq!(nv12[0], 235);
        assert_eq!(nv12[16], 128);
        assert_eq!(nv12[17], 128);
    }
}
