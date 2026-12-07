import Config

config :ash, default_string_length_count: :codepoints

config :soot_segments,
  ash_domains: [SootSegments.Domain]

if File.exists?(Path.join([__DIR__, "#{config_env()}.exs"])) do
  import_config "#{config_env()}.exs"
end
