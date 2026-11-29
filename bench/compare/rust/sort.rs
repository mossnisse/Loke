const N: usize = 10_000_000;

fn main() {
    let mut data = vec![0u64; N];
    let mut x: u64 = 88172645463325252;
    for d in data.iter_mut() {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        *d = x;
    }
    data.sort_unstable();
    let mut acc = 0u64;
    for &d in &data {
        acc = acc.wrapping_mul(31).wrapping_add(d);
    }
    println!("{} {}", data.is_sorted(), acc);
}
