import Config

config :edge, ecto_repos: [Edge.Repo]
config :phoenix, :json_library, Jason
config :logger, level: :warning
