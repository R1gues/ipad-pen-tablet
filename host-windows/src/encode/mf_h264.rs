//! Low-latency Windows Media Foundation H.264 encoder (hardware MFT with software fallback).

use thiserror::Error;
use windows::core::{Interface, VARIANT};
use windows::Win32::Media::MediaFoundation::{
    eAVEncCommonRateControlMode_CBR, eAVEncH264VProfile_Main, CODECAPI_AVEncCommonRateControlMode,
    CODECAPI_AVEncMPVDefaultBPictureCount, CODECAPI_AVEncMPVGOPSize,
    CODECAPI_AVEncVideoForceKeyFrame, CODECAPI_AVLowLatencyMode, ICodecAPI, IMFActivate,
    IMFMediaBuffer, IMFSample, IMFTransform, MFCreateMediaType, MFCreateMemoryBuffer,
    MFCreateSample, MFMediaType_Video, MFSampleExtension_CleanPoint, MFShutdown, MFStartup,
    MFTEnumEx, MFVideoFormat_H264, MFVideoFormat_NV12, MFVideoInterlace_Progressive,
    MFSTARTUP_NOSOCKET, MFT_CATEGORY_VIDEO_ENCODER, MFT_ENUM_FLAG_HARDWARE,
    MFT_ENUM_FLAG_SORTANDFILTER, MFT_ENUM_FLAG_SYNCMFT, MFT_MESSAGE_NOTIFY_BEGIN_STREAMING,
    MFT_MESSAGE_NOTIFY_END_OF_STREAM, MFT_MESSAGE_NOTIFY_START_OF_STREAM, MFT_OUTPUT_DATA_BUFFER,
    MFT_OUTPUT_STREAM_PROVIDES_SAMPLES, MFT_REGISTER_TYPE_INFO, MF_E_TRANSFORM_NEED_MORE_INPUT,
    MF_MT_AVG_BITRATE, MF_MT_FRAME_RATE, MF_MT_FRAME_SIZE, MF_MT_INTERLACE_MODE, MF_MT_MAJOR_TYPE,
    MF_MT_MPEG2_PROFILE, MF_MT_SUBTYPE, MF_TRANSFORM_ASYNC, MF_TRANSFORM_ASYNC_UNLOCK, MF_VERSION,
};
use windows::Win32::System::Com::{CoInitializeEx, CoTaskMemFree, COINIT_MULTITHREADED};

/// Encoded Annex-B H.264 access unit.
#[derive(Debug)]
pub struct EncodedFrame {
    pub data: Vec<u8>,
    pub is_keyframe: bool,
}

/// Errors returned by the Media Foundation H.264 encoder.
#[derive(Debug, Error)]
pub enum EncodeError {
    #[error("no H.264 Media Foundation encoder MFT available on this system")]
    NoEncoderFound,

    #[error("Media Foundation error: {0}")]
    Windows(#[from] windows::core::Error),
}

/// Hardware-accelerated (NVENC/AMF/QSV) H.264 encoder using Windows Media Foundation,
/// falling back automatically to the built-in Windows synchronous H.264 MFT if needed.
pub struct MfH264Encoder {
    transform: IMFTransform,
    codec_api: Option<ICodecAPI>,
    mft_provides_samples: bool,
    output_buf_size: u32,
    frame_duration_100ns: i64,
    /// Human-readable name of the active encoder backend.
    pub backend_name: String,
}

impl MfH264Encoder {
    /// Initializes an H.264 encoder for NV12 frames of `width x height` at `fps` and `bitrate_bps`.
    pub fn new(width: u32, height: u32, fps: u32, bitrate_bps: u32) -> Result<Self, EncodeError> {
        // SAFETY: COM + Media Foundation initialization on the encoder thread.
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
            MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET)?;

            let (transform, backend_name) = create_h264_mft()?;

            // Unlock asynchronous hardware MFTs if required.
            if let Ok(attrs) = transform.GetAttributes() {
                if attrs.GetUINT32(&MF_TRANSFORM_ASYNC).unwrap_or(0) != 0 {
                    let _ = attrs.SetUINT32(&MF_TRANSFORM_ASYNC_UNLOCK, 1);
                }
            }

            let codec_api = transform.cast::<ICodecAPI>().ok();
            if let Some(ref api) = codec_api {
                let _ = api.SetValue(&CODECAPI_AVLowLatencyMode, &VARIANT::from(true));
                let _ = api.SetValue(
                    &CODECAPI_AVEncCommonRateControlMode,
                    &VARIANT::from(eAVEncCommonRateControlMode_CBR.0 as u32),
                );
                let _ = api.SetValue(&CODECAPI_AVEncMPVDefaultBPictureCount, &VARIANT::from(0u32));
                let _ = api.SetValue(&CODECAPI_AVEncMPVGOPSize, &VARIANT::from(fps * 2));
            }

            let frame_size = pack_u64(width, height);
            let frame_rate = pack_u64(fps, 1);

            // Configure H.264 output media type first (required by MF video encoders).
            let out_type = MFCreateMediaType()?;
            out_type.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
            out_type.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_H264)?;
            out_type.SetUINT32(&MF_MT_AVG_BITRATE, bitrate_bps)?;
            out_type.SetUINT64(&MF_MT_FRAME_SIZE, frame_size)?;
            out_type.SetUINT64(&MF_MT_FRAME_RATE, frame_rate)?;
            out_type.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
            out_type.SetUINT32(&MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Main.0 as u32)?;
            transform.SetOutputType(0, &out_type, 0)?;

            // Configure NV12 input media type.
            let in_type = MFCreateMediaType()?;
            in_type.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
            in_type.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_NV12)?;
            in_type.SetUINT64(&MF_MT_FRAME_SIZE, frame_size)?;
            in_type.SetUINT64(&MF_MT_FRAME_RATE, frame_rate)?;
            in_type.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
            transform.SetInputType(0, &in_type, 0)?;

            let out_stream_info = transform.GetOutputStreamInfo(0)?;
            let mft_provides_samples =
                (out_stream_info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0 as u32) != 0;
            let output_buf_size = out_stream_info.cbSize.max(width * height);

            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)?;
            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)?;

            Ok(Self {
                transform,
                codec_api,
                mft_provides_samples,
                output_buf_size,
                frame_duration_100ns: 10_000_000 / i64::from(fps.max(1)),
                backend_name,
            })
        }
    }

    /// Feeds one NV12 frame into the encoder and returns an Annex-B H.264 frame when ready.
    pub fn encode_nv12(
        &mut self,
        nv12: &[u8],
        pts_100ns: i64,
        force_keyframe: bool,
    ) -> Result<Option<EncodedFrame>, EncodeError> {
        // SAFETY: Valid MF sample lifecycle and buffer locking.
        unsafe {
            if force_keyframe {
                if let Some(ref api) = self.codec_api {
                    let _ = api.SetValue(&CODECAPI_AVEncVideoForceKeyFrame, &VARIANT::from(1u32));
                }
            }

            let sample = MFCreateSample()?;
            let buffer = MFCreateMemoryBuffer(nv12.len() as u32)?;

            let mut dst_ptr = std::ptr::null_mut();
            buffer.Lock(&mut dst_ptr, None, None)?;
            std::ptr::copy_nonoverlapping(nv12.as_ptr(), dst_ptr, nv12.len());
            buffer.Unlock()?;
            buffer.SetCurrentLength(nv12.len() as u32)?;

            sample.AddBuffer(&buffer)?;
            sample.SetSampleTime(pts_100ns)?;
            sample.SetSampleDuration(self.frame_duration_100ns)?;

            self.transform.ProcessInput(0, &sample, 0)?;
            self.drain_output()
        }
    }

    unsafe fn drain_output(&mut self) -> Result<Option<EncodedFrame>, EncodeError> {
        let mut out_sample_holder: Option<IMFSample> = None;
        if !self.mft_provides_samples {
            let sample = MFCreateSample()?;
            let buf = MFCreateMemoryBuffer(self.output_buf_size)?;
            sample.AddBuffer(&buf)?;
            out_sample_holder = Some(sample);
        }

        let mut output_buffers = [MFT_OUTPUT_DATA_BUFFER {
            dwStreamID: 0,
            pSample: std::mem::ManuallyDrop::new(out_sample_holder),
            dwStatus: 0,
            pEvents: std::mem::ManuallyDrop::new(None),
        }];
        let mut status = 0u32;

        let res = self
            .transform
            .ProcessOutput(0, &mut output_buffers, &mut status);

        let produced_sample = std::mem::ManuallyDrop::into_inner(output_buffers[0].pSample.clone());
        // Clean up original ManuallyDrop slots to prevent COM refcount leaks.
        let _ = std::mem::ManuallyDrop::into_inner(std::ptr::read(&output_buffers[0].pSample));
        let _ = std::mem::ManuallyDrop::into_inner(std::ptr::read(&output_buffers[0].pEvents));

        if let Err(err) = res {
            if err.code() == MF_E_TRANSFORM_NEED_MORE_INPUT {
                return Ok(None);
            }
            return Err(EncodeError::Windows(err));
        }

        let Some(sample) = produced_sample else {
            return Ok(None);
        };

        let is_keyframe = sample.GetUINT32(&MFSampleExtension_CleanPoint).unwrap_or(0) != 0;
        let buffer: IMFMediaBuffer = sample.ConvertToContiguousBuffer()?;
        let mut ptr = std::ptr::null_mut();
        let mut current_len = 0u32;
        buffer.Lock(&mut ptr, None, Some(&mut current_len))?;
        let data = std::slice::from_raw_parts(ptr, current_len as usize).to_vec();
        buffer.Unlock()?;

        Ok(Some(EncodedFrame { data, is_keyframe }))
    }
}

impl Drop for MfH264Encoder {
    fn drop(&mut self) {
        // SAFETY: Clean shutdown of MF transform and MF runtime.
        unsafe {
            let _ = self
                .transform
                .ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
            let _ = MFShutdown();
        }
    }
}

unsafe fn create_h264_mft() -> Result<(IMFTransform, String), EncodeError> {
    let output_info = MFT_REGISTER_TYPE_INFO {
        guidMajorType: MFMediaType_Video,
        guidSubtype: MFVideoFormat_H264,
    };

    // Prefer hardware MFT (NVENC / AMF / Intel QSV), fall back to synchronous software MFT.
    for (flags, label) in [
        (
            MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER,
            "Hardware H.264 MFT",
        ),
        (
            MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER,
            "Software H.264 MFT",
        ),
    ] {
        let mut activates_ptr: *mut Option<IMFActivate> = std::ptr::null_mut();
        let mut count = 0u32;
        if MFTEnumEx(
            MFT_CATEGORY_VIDEO_ENCODER,
            flags,
            None,
            Some(&output_info),
            &mut activates_ptr,
            &mut count,
        )
        .is_ok()
            && count > 0
            && !activates_ptr.is_null()
        {
            let slice = std::slice::from_raw_parts(activates_ptr, count as usize);
            let mut activated: Option<IMFTransform> = None;
            for act in slice.iter().flatten() {
                if let Ok(mft) = act.ActivateObject::<IMFTransform>() {
                    activated = Some(mft);
                    break;
                }
            }
            // Drop COM pointers before freeing the CoTaskMem array.
            for item in std::slice::from_raw_parts_mut(activates_ptr, count as usize) {
                let _ = item.take();
            }
            CoTaskMemFree(Some(activates_ptr.cast()));

            if let Some(mft) = activated {
                return Ok((mft, label.to_owned()));
            }
        }
    }

    Err(EncodeError::NoEncoderFound)
}

#[inline]
fn pack_u64(high: u32, low: u32) -> u64 {
    (u64::from(high) << 32) | u64::from(low)
}
