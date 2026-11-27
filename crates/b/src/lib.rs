/// 1 を足す（検証: b だけの変更）。
pub fn inc(x: u32) -> u32 {
    verify_a::add(x, 1)
}

#[cfg(test)]
mod tests {
    #[test]
    fn increments() {
        assert_eq!(super::inc(1), 2);
    }
}
