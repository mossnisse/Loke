use std::collections::HashMap;

const N: u64 = 4_000_000;

fn mix(i: u64) -> u64 {
    let mut z = i.wrapping_mul(0x9E3779B97F4A7C15);
    z = (z ^ (z >> 30)).wrapping_mul(0xBF58476D1CE4E5B9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94D049BB133111EB);
    z ^ (z >> 31)
}

fn main() {
    // The standard HashMap with its default (SipHash) hasher.
    let mut m: HashMap<u64, u64> = HashMap::new();
    for i in 0..N {
        m.insert(mix(i), i);
    }
    let mut hits = 0i64;
    let mut sum = 0u64;
    for i in 0..2 * N {
        if let Some(v) = m.get(&mix(i)) {
            hits += 1;
            sum = sum.wrapping_add(*v);
        }
    }
    println!("{} {} {}", m.len(), hits, sum);
}
