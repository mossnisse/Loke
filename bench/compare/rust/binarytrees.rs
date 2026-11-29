const MAX_DEPTH: u32 = 18;
const MIN_DEPTH: u32 = 4;

struct Node {
    left: Option<Box<Node>>,
    right: Option<Box<Node>>,
}

fn build(depth: u32) -> Box<Node> {
    if depth == 0 {
        Box::new(Node { left: None, right: None })
    } else {
        Box::new(Node { left: Some(build(depth - 1)), right: Some(build(depth - 1)) })
    }
}

fn check(n: &Node) -> i64 {
    let mut total = 1;
    if let Some(l) = &n.left {
        total += check(l);
    }
    if let Some(r) = &n.right {
        total += check(r);
    }
    total
}

fn main() {
    let stretch = MAX_DEPTH + 1;
    {
        let t = build(stretch);
        println!("stretch tree of depth {} check: {}", stretch, check(&t));
    }
    let long_lived = build(MAX_DEPTH);
    let mut depth = MIN_DEPTH;
    while depth <= MAX_DEPTH {
        let iterations = 1i64 << (MAX_DEPTH - depth + MIN_DEPTH);
        let mut total = 0;
        for _ in 0..iterations {
            let t = build(depth);
            total += check(&t);
        }
        println!("{} trees of depth {} check: {}", iterations, depth, total);
        depth += 2;
    }
    println!("long lived tree of depth {} check: {}", MAX_DEPTH, check(&long_lived));
}
