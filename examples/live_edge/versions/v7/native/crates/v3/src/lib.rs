// Version 3: REGRESSION. Only the first half of the input is hashed. It still returns a plausible number, so nothing crashes: the answers are just wrong.
#[rustler::nif]
fn checksum(data: rustler::Binary) -> u32 {
    let mut h: u32 = 0x811c9dc5;
    for b in &data.as_slice()[..data.len() / 2] {
        h ^= *b as u32;
        h = h.wrapping_mul(0x01000193);
    }
    h
}

#[rustler::nif]
fn version() -> u32 {
    3
}

rustler::init!("Elixir.Native.Nif.V3");
