//! Relative-distance buckets, coarser with distance as in T5's relative bias.

/// Number of distance buckets: 1, 2, 3, 4–5, 6–8, 9–16.
pub const BUCKETS: usize = 6;
/// Largest token distance that carries any weight.
pub const MAX_DISTANCE: usize = 16;

/// Bucket index of a token distance, or `None` outside 1..=16.
#[inline]
pub fn bucket(distance: usize) -> Option<u8> {
    match distance {
        1 => Some(0),
        2 => Some(1),
        3 => Some(2),
        4..=5 => Some(3),
        6..=8 => Some(4),
        9..=16 => Some(5),
        _ => None,
    }
}

/// Number of distances that fall in each bucket.
pub const WIDTHS: [u32; BUCKETS] = [1, 1, 1, 2, 3, 8];

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn boundaries() {
        let expected = [
            (0, None),
            (1, Some(0)),
            (2, Some(1)),
            (3, Some(2)),
            (4, Some(3)),
            (5, Some(3)),
            (6, Some(4)),
            (8, Some(4)),
            (9, Some(5)),
            (16, Some(5)),
            (17, None),
        ];
        for (distance, bucket_index) in expected {
            assert_eq!(bucket(distance), bucket_index, "distance {distance}");
        }
        let total: u32 = WIDTHS.iter().sum();
        assert_eq!(total as usize, MAX_DISTANCE);
    }
}
