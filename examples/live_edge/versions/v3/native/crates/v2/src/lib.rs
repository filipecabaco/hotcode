// Version 2: the same algorithm, a different build (a rewritten loop).
#[rustler::nif]
fn checksum(data: rustler::Binary) -> u32 {
    let mut h: u32 = 0x811c9dc5;
    data.as_slice().iter().fold(h, |h, b| (h ^ *b as u32).wrapping_mul(0x01000193))
}

#[rustler::nif]
fn version() -> u32 {
    2
}

rustler::init!("Elixir.Native.Nif.V2");
