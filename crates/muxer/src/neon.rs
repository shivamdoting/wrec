//! ARM64 NEON fast paths for ISO BMFF box packing and NAL scanning,
//! with bit-exact scalar fallbacks for non-aarch64 targets.

/// Writes `src` `u32` words into `dst` in big-endian byte order.
/// Panics if `dst.len() < src.len() * 4`.
#[inline]
pub fn pack_be32_slice(src: &[u32], dst: &mut [u8]) {
    assert!(dst.len() >= src.len() * 4);
    #[cfg(target_arch = "aarch64")]
    {
        // SAFETY: NEON is mandatory on all 64-bit ARMv8/Apple Silicon CPUs.
        unsafe { pack_be32_neon(src, dst) };
    }
    #[cfg(not(target_arch = "aarch64"))]
    {
        pack_be32_scalar(src, dst);
    }
}

#[allow(dead_code)]
#[inline]
pub(crate) fn pack_be32_scalar(src: &[u32], dst: &mut [u8]) {
    for (i, &val) in src.iter().enumerate() {
        let be = val.to_be_bytes();
        let off = i * 4;
        dst[off..off + 4].copy_from_slice(&be);
    }
}

#[cfg(target_arch = "aarch64")]
#[target_feature(enable = "neon")]
unsafe fn pack_be32_neon(src: &[u32], dst: &mut [u8]) {
    use core::arch::aarch64::{vld1q_u32, vreinterpretq_u8_u32, vrev32q_u8, vst1q_u8};

    let mut i = 0usize;
    let n = src.len();
    while i + 4 <= n {
        let words = vld1q_u32(src.as_ptr().add(i));
        let swapped = vrev32q_u8(vreinterpretq_u8_u32(words));
        vst1q_u8(dst.as_mut_ptr().add(i * 4), swapped);
        i += 4;
    }
    while i < n {
        let be = src[i].to_be_bytes();
        let off = i * 4;
        core::ptr::copy_nonoverlapping(be.as_ptr(), dst.as_mut_ptr().add(off), 4);
        i += 1;
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidNalError;

/// Scans a 4-byte length-prefixed (HVCC or AVCC) compressed access unit and returns
/// `true` if it contains a valid random-access / IDR sync NAL unit and all lengths
/// stay strictly within `data.len()`.
pub fn validate_and_detect_sync_nal(data: &[u8], is_hevc: bool) -> Result<bool, InvalidNalError> {
    let mut offset = 0usize;
    let mut saw_nal = false;
    let mut is_sync = false;
    while offset + 4 <= data.len() {
        let len = u32::from_be_bytes([
            data[offset],
            data[offset + 1],
            data[offset + 2],
            data[offset + 3],
        ]) as usize;
        offset += 4;
        let Some(end) = offset.checked_add(len) else {
            return Err(InvalidNalError);
        };
        if len == 0 || end > data.len() {
            return Err(InvalidNalError);
        }
        let header = data[offset];
        if is_hevc {
            let nal_type = (header >> 1) & 0x3F;
            // HEVC IRAP NAL unit types: BLA/IDR/CRA (16..=21)
            if (16..=21).contains(&nal_type) {
                is_sync = true;
            }
        } else {
            let nal_type = header & 0x1F;
            // H.264 IDR slice = 5
            if nal_type == 5 {
                is_sync = true;
            }
        }
        saw_nal = true;
        offset += len;
    }
    if !saw_nal || offset != data.len() {
        return Err(InvalidNalError);
    }
    Ok(is_sync)
}

/// Vectorized Annex-B start code (`0x00 0x00 0x01`) presence probe using ARM64 NEON
/// `vceqq_u8` to reject accidental Annex-B input before writing into an AVCC/HVCC mdat.
pub fn contains_annex_b_start_code(data: &[u8]) -> bool {
    if data.len() < 3 {
        return false;
    }
    #[cfg(target_arch = "aarch64")]
    {
        // SAFETY: NEON is always available on aarch64.
        unsafe { contains_annex_b_neon(data) }
    }
    #[cfg(not(target_arch = "aarch64"))]
    {
        contains_annex_b_scalar(data)
    }
}

#[allow(dead_code)]
pub(crate) fn contains_annex_b_scalar(data: &[u8]) -> bool {
    data.windows(3).any(|w| w == [0, 0, 1])
}

#[cfg(target_arch = "aarch64")]
#[target_feature(enable = "neon")]
unsafe fn contains_annex_b_neon(data: &[u8]) -> bool {
    use core::arch::aarch64::{vandq_u8, vceqq_u8, vdupq_n_u8, vld1q_u8, vmaxvq_u8};

    let zero = vdupq_n_u8(0);
    let one = vdupq_n_u8(1);
    let mut i = 0usize;
    let limit = data.len().saturating_sub(18);
    while i < limit {
        let v0 = vld1q_u8(data.as_ptr().add(i));
        let v1 = vld1q_u8(data.as_ptr().add(i + 1));
        let v2 = vld1q_u8(data.as_ptr().add(i + 2));
        let m = vandq_u8(
            vandq_u8(vceqq_u8(v0, zero), vceqq_u8(v1, zero)),
            vceqq_u8(v2, one),
        );
        if vmaxvq_u8(m) != 0 {
            return true;
        }
        i += 16;
    }
    contains_annex_b_scalar(&data[i..])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn neon_and_scalar_pack_be32_match() {
        let words: Vec<u32> = (0..37)
            .map(|i: u32| 0x0102_0304u32.wrapping_add(i.wrapping_mul(0x1122_3344)))
            .collect();
        let mut a = vec![0u8; words.len() * 4];
        let mut b = vec![0u8; words.len() * 4];
        pack_be32_slice(&words, &mut a);
        pack_be32_scalar(&words, &mut b);
        assert_eq!(a, b);
    }

    #[test]
    fn detects_hevc_and_h264_idr_nals() {
        // HEVC IDR_W_RADL (type 19 -> (19 << 1) = 0x26)
        let hevc = [0, 0, 0, 3, 0x26, 0x01, 0xAF];
        assert_eq!(validate_and_detect_sync_nal(&hevc, true), Ok(true));

        // HEVC TRAIL_R (type 1 -> 0x02)
        let hevc_p = [0, 0, 0, 3, 0x02, 0x01, 0x55];
        assert_eq!(validate_and_detect_sync_nal(&hevc_p, true), Ok(false));

        // H.264 IDR (type 5 -> 0x65)
        let h264 = [0, 0, 0, 2, 0x65, 0x88];
        assert_eq!(validate_and_detect_sync_nal(&h264, false), Ok(true));

        // Truncated length fails
        let bad = [0, 0, 0, 99, 0x65];
        assert_eq!(
            validate_and_detect_sync_nal(&bad, false),
            Err(InvalidNalError)
        );
    }

    #[test]
    fn annex_b_probe_matches_scalar() {
        let mut buf = vec![0xAAu8; 64];
        assert!(!contains_annex_b_start_code(&buf));
        buf[41] = 0;
        buf[42] = 0;
        buf[43] = 1;
        assert!(contains_annex_b_start_code(&buf));
        assert_eq!(
            contains_annex_b_start_code(&buf),
            contains_annex_b_scalar(&buf)
        );
    }
}
