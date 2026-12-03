import Config

config :pulse, ecto_repos: [Pulse.Repo]
config :phoenix, :json_library, Jason
config :logger, level: :warning
