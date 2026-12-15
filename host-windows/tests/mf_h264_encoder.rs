use ipad_pen_host::encode::mf_h264::{EncodeError, MfH264Encoder};

#[test]
fn mf_h264_encoder_should_encode_nv12_frames_without_error() {
    let width = 1920u32;
    let height = 1080u32;
    let mut encoder = match MfH264Encoder::new(width, height, 60, 12_000_000) {
        Ok(enc) => enc,
        Err(EncodeError::NoEncoderFound) => {
            // Headless CI VMs without Media Feature Pack may have no H.264 MFT installed.
            return;
        }
        Err(err) => panic!("MfH264Encoder::new failed: {err}"),
    };

    let nv12 = vec![128u8; (width * height * 3 / 2) as usize];
    let mut produced_frames = 0usize;
    let mut saw_keyframe = false;

    for i in 0..10i64 {
        let pts_100ns = i * (10_000_000 / 60);
        let encoded = encoder
            .encode_nv12(&nv12, pts_100ns, i == 0)
            .unwrap_or_else(|e| panic!("encode_nv12 failed at frame {i}: {e}"));
        if let Some(frame) = encoded {
            produced_frames += 1;
            if frame.is_keyframe {
                saw_keyframe = true;
            }
            assert!(
                frame.data.starts_with(&[0, 0, 0, 1]) || frame.data.starts_with(&[0, 0, 1]),
                "encoded frame {i} should start with an Annex-B start code"
            );
        }
    }

    assert!(
        produced_frames > 0,
        "encoder ({}) should produce at least one H.264 frame",
        encoder.backend_name
    );
    assert!(
        saw_keyframe,
        "encoder ({}) should produce at least one keyframe",
        encoder.backend_name
    );
}
