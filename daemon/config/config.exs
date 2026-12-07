import Config

config :logger, :console,
  level: :info,
  format: "$time [$level] $message\n"

if config_env() == :test do
  import_config "test.exs"
end
