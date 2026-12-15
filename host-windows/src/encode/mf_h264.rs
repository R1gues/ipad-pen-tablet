//! Low-latency Windows Media Foundation H.264 encoder (hardware MFT with software fallback).

use std::collections::VecDeque;

use thiserror::Error;
use windows::core::{Interface, VARIANT};
use windows::Win32::Media::MediaFoundation::{
    eAVEncCommonRateControlMode_CBR, eAVEncH264VProfile_Main, CODECAPI_AVEncCommonRateControlMode,
    CODECAPI_AVEncMPVDefaultBPictureCount, CODECAPI_AVEncMPVGOPSize,
    CODECAPI_AVEncVideoForceKeyFrame, CODECAPI_AVLowLatencyMode, ICodecAPI, IMFActivate,
    IMFMediaBuffer, IMFMediaEventGenerator, IMFSample, IMFTransform, MEError,
    METransformDrainComplete, METransformHaveOutput, METransformNeedInput, MFCreateMediaType,
    MFCreateMemoryBuffer, MFCreateSample, MFMediaType_Video, MFSampleExtension_CleanPoint,
    MFShutdown, MFStartup, MFTEnumEx, MFT_FRIENDLY_NAME_Attribute, MFVideoFormat_H264,
    MFVideoFormat_NV12, MFVideoInterlace_Progressive, MEDIA_EVENT_GENERATOR_GET_EVENT_FLAGS,
    MFSTARTUP_NOSOCKET, MFT_CATEGORY_VIDEO_ENCODER, MFT_ENUM_FLAG_ASYNCMFT, MFT_ENUM_FLAG_HARDWARE,
    MFT_ENUM_FLAG_SORTANDFILTER, MFT_ENUM_FLAG_SYNCMFT, MFT_MESSAGE_NOTIFY_BEGIN_STREAMING,
    MFT_MESSAGE_NOTIFY_END_OF_STREAM, MFT_MESSAGE_NOTIFY_START_OF_STREAM, MFT_OUTPUT_DATA_BUFFER,
    MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES, MFT_OUTPUT_STREAM_PROVIDES_SAMPLES,
    MFT_REGISTER_TYPE_INFO, MF_EVENT_FLAG_NO_WAIT, MF_E_NO_EVENTS_AVAILABLE,
    MF_E_TRANSFORM_NEED_MORE_INPUT, MF_E_TRANSFORM_STREAM_CHANGE, MF_MT_AVG_BITRATE,
    MF_MT_FRAME_RATE, MF_MT_FRAME_SIZE, MF_MT_INTERLACE_MODE, MF_MT_MAJOR_TYPE,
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
    event_gen: Option<IMFMediaEventGenerator>,
    codec_api: Option<ICodecAPI>,
    mft_provides_samples: bool,
    output_buf_size: u32,
    frame_duration_100ns: i64,
    pending_need_input: u32,
    pending_outputs: VecDeque<EncodedFrame>,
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

            // Unlock asynchronous hardware MFTs and obtain their event generator.
            let mut event_gen: Option<IMFMediaEventGenerator> = None;
            if let Ok(attrs) = transform.GetAttributes() {
                if attrs.GetUINT32(&MF_TRANSFORM_ASYNC).unwrap_or(0) != 0 {
                    attrs.SetUINT32(&MF_TRANSFORM_ASYNC_UNLOCK, 1)?;
                    event_gen = Some(transform.cast::<IMFMediaEventGenerator>()?);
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
            let provides_mask = (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0
                | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES.0) as u32;
            let mft_provides_samples = (out_stream_info.dwFlags & provides_mask) != 0;
            let output_buf_size = out_stream_info.cbSize.max(width * height);

            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)?;
            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)?;

            Ok(Self {
                transform,
                event_gen,
                codec_api,
                mft_provides_samples,
                output_buf_size,
                frame_duration_100ns: 10_000_000 / i64::from(fps.max(1)),
                pending_need_input: 0,
                pending_outputs: VecDeque::new(),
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

            if self.event_gen.is_some() {
                // Async MFT protocol: wait for METransformNeedInput before ProcessInput.
                while self.pending_need_input == 0 {
                    self.pump_next_event(true)?;
                }
                self.pending_need_input -= 1;
                self.transform.ProcessInput(0, &sample, 0)?;

                // Drain any immediately queued events; if no output yet, wait for either
                // METransformHaveOutput (encoded frame ready) or METransformNeedInput
                // (encoder wants another frame in its pipeline during initial warmup).
                while self.pump_next_event(false)? {}
                if self.pending_outputs.is_empty() && self.pending_need_input == 0 {
                    while self.pending_outputs.is_empty() && self.pending_need_input == 0 {
                        self.pump_next_event(true)?;
                    }
                    while self.pump_next_event(false)? {}
                }

                Ok(self.pending_outputs.pop_front())
            } else {
                // Synchronous MFT protocol.
                self.transform.ProcessInput(0, &sample, 0)?;
                self.drain_output()
            }
        }
    }

    /// Reads one event from the async MFT's `IMFMediaEventGenerator`.
    /// Returns `Ok(true)` if an event was processed, `Ok(false)` when `blocking == false`
    /// and no event is currently queued.
    unsafe fn pump_next_event(&mut self, blocking: bool) -> Result<bool, EncodeError> {
        let Some(ref event_gen) = self.event_gen else {
            return Ok(false);
        };
        let flags = if blocking {
            MEDIA_EVENT_GENERATOR_GET_EVENT_FLAGS(0)
        } else {
            MF_EVENT_FLAG_NO_WAIT
        };

        let event = match event_gen.GetEvent(flags) {
            Ok(ev) => ev,
            Err(err) if !blocking && err.code() == MF_E_NO_EVENTS_AVAILABLE => {
                return Ok(false);
            }
            Err(err) => return Err(EncodeError::Windows(err)),
        };

        let event_type = event.GetType()?;
        if event_type == METransformNeedInput.0 as u32 {
            self.pending_need_input += 1;
        } else if event_type == METransformHaveOutput.0 as u32 {
            if let Some(frame) = self.drain_output()? {
                self.pending_outputs.push_back(frame);
            }
        } else if event_type == MEError.0 as u32 {
            let status = event.GetStatus()?;
            if status.is_err() {
                return Err(EncodeError::Windows(windows::core::Error::from(status)));
            }
        } else if event_type == METransformDrainComplete.0 as u32 {
            // Ignored during normal streaming.
        }

        Ok(true)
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
            if err.code() == MF_E_TRANSFORM_STREAM_CHANGE {
                if let Ok(new_type) = self.transform.GetOutputAvailableType(0, 0) {
                    self.transform.SetOutputType(0, &new_type, 0)?;
                    let info = self.transform.GetOutputStreamInfo(0)?;
                    let provides_mask = (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0
                        | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES.0)
                        as u32;
                    self.mft_provides_samples = (info.dwFlags & provides_mask) != 0;
                    self.output_buf_size = info.cbSize.max(self.output_buf_size);
                }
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
    for (flags, fallback_label) in [
        (
            MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_ASYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER,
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
            let mut activated: Option<(IMFTransform, String)> = None;
            for act in slice.iter().flatten() {
                if let Ok(mft) = act.ActivateObject::<IMFTransform>() {
                    let friendly =
                        read_friendly_name(act).unwrap_or_else(|| fallback_label.to_owned());
                    activated = Some((mft, friendly));
                    break;
                }
            }
            // Drop COM pointers before freeing the CoTaskMem array.
            for item in std::slice::from_raw_parts_mut(activates_ptr, count as usize) {
                let _ = item.take();
            }
            CoTaskMemFree(Some(activates_ptr.cast()));

            if let Some(result) = activated {
                return Ok(result);
            }
        }
    }

    Err(EncodeError::NoEncoderFound)
}

unsafe fn read_friendly_name(activate: &IMFActivate) -> Option<String> {
    let mut len = 0u32;
    activate
        .GetStringLength(&MFT_FRIENDLY_NAME_Attribute)
        .ok()
        .map(|l| len = l)?;
    if len == 0 {
        return None;
    }
    let mut buf = vec![0u16; (len + 1) as usize];
    activate
        .GetString(&MFT_FRIENDLY_NAME_Attribute, &mut buf, None)
        .ok()?;
    let end = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    let name = String::from_utf16_lossy(&buf[..end]).trim().to_owned();
    if name.is_empty() {
        None
    } else {
        Some(name)
    }
}

#[inline]
fn pack_u64(high: u32, low: u32) -> u64 {
    (u64::from(high) << 32) | u64::from(low)
}
