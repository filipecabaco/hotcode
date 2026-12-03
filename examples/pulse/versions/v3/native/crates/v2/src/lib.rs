// The same FNV-1a, rewritten as a fold: a new library, so a new module.
#[rustler::nif]
fn checksum(data: rustler::Binary) -> u32 {
    data.as_slice()
        .iter()
        .fold(0x811c9dc5, |h, b| (h ^ *b as u32).wrapping_mul(0x01000193))
}

#[rustler::nif]
fn version() -> u32 {
    2
}

rustler::init!("Elixir.Pulse.Native.V2");
