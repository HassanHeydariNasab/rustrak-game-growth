mod game_growth;

#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

fn main() -> std::io::Result<()> {
    rustrak::server::run(|host| game_growth::register(host).map_err(std::io::Error::other))
}
