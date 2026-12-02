// Version 1: FNV-1a, 32 bit.
#[rustler::nif]
fn checksum(data: rustler::Binary) -> u32 {
    let mut h: u32 = 0x811c9dc5;
    for b in data.as_slice() {
        h ^= *b as u32;
        h = h.wrapping_mul(0x01000193);
    }
    h
}

#[rustler::nif]
fn version() -> u32 {
    1
}

rustler::init!("Elixir.Native.Nif.V1");
