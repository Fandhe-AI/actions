/// 1 を足す。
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
