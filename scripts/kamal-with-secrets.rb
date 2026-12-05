# Runs Kamal with the production secrets loaded from a file outside the
# repository. api/bin/kamal and worker/bin/kamal call it from their directory.
#
# The file (MEDIA_ENGINE_SECRETS, default ~/.config/media-engine/production.env)
# is either one you keep with chmod 600 or the .env file 1Password Environments
# mounts. api/.env.production.example lists every name.
#
# It is parsed here rather than sourced by a shell: plain KEY=value lines, values
# optionally in single or double quotes, nothing expanded or run. Password
# managers write values unquoted, and a shell would split a value at its spaces
# or drop its backslashes.
#
# The PEM values (*_PEM) may be on one line with literal \n between the lines,
# which is how a single-line field holds a certificate. They are turned back
# into real lines and checked before Kamal sees them.

path = ENV.fetch("MEDIA_ENGINE_SECRETS", File.expand_path("~/.config/media-engine/production.env"))
abort "Missing #{path}. See docs/runbooks/production.md, \"Secrets file\"." unless File.exist?(path)
# 1Password mounts its file as a named pipe that it guards itself; a regular
# file must be readable only by you.
if File.file?(path) && (File.stat(path).mode & 0o077) != 0
  abort "#{path} must be readable only by you: chmod 600 \"#{path}\""
end

def unquote(value)
  value = value.strip
  if value.length >= 2 && value[0] == value[-1] && [ "'", '"' ].include?(value[0])
    inner = value[1..-2]
    value[0] == '"' ? inner.gsub('\\"', '"') : inner
  else
    value
  end
end

values = {}
lines = File.read(path).lines
until lines.empty?
  line = lines.shift.chomp
  next if line.strip.empty? || line.lstrip.start_with?("#")

  name, value = line.sub(/\A\s*export\s+/, "").split("=", 2)
  abort "#{path}: a line has no '=' (#{name.to_s.strip[0, 40]})" if value.nil?

  # A quoted value may also span real lines: read on to the closing quote.
  value = value.strip
  quote = value[0]
  if [ "'", '"' ].include?(quote)
    closed = ->(v) { v.length > 1 && v.end_with?(quote) }
    value += "\n" + lines.shift.chomp.rstrip until closed.call(value) || lines.empty?
    abort "#{path}: #{name.strip} has no closing #{quote}" unless closed.call(value)
  end
  values[name.strip] = unquote(value)
end

values.each_key.select { _1.end_with?("_PEM") }.each do |name|
  next if values[name].empty?

  pem = values[name]
  pem = unquote(pem) while pem.length >= 2 && pem[0] == pem[-1] && [ "'", '"' ].include?(pem[0])
  pem = pem.gsub('\\n', "\n").delete("\r").strip + "\n"
  unless pem.match?(%r{\A-----BEGIN [A-Z ]+-----\n[A-Za-z0-9+/=\n]+\n-----END [A-Z ]+-----\n\z})
    abort "#{name} isn't a PEM block. Paste it on one line with \\n between its lines " \
          '(docs/runbooks/production.md, "Secrets file").'
  end
  values[name] = pem
end

ENV.update(values)
exec "kamal", *ARGV
