//! Text normalisation shared by corpus preparation and runtime lookups.
//! Matches MoodTokenizer: NFKC compatibility mapping, then lowercase.

use unicode_normalization::UnicodeNormalization;

pub fn normalize(text: &str) -> String {
    text.nfkc().collect::<String>().to_lowercase()
}

#[inline]
pub fn is_latin(c: char) -> bool {
    c.is_ascii_alphanumeric()
}

#[inline]
pub fn is_katakana(c: char) -> bool {
    ('\u{30A1}'..='\u{30FC}').contains(&c)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn folds_width_and_case() {
        assert_eq!(normalize("ＲｅａｃｔでＡＰＩ"), "reactでapi");
        assert_eq!(normalize("ｶﾀｶﾅ"), "カタカナ");
    }
}
