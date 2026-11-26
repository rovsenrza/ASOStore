#!/usr/bin/env ruby
# frozen_string_literal: true

# Creates the APNs push (and, where calls are supported, VoIP) certificates a team needs for the
# notification relays, via the Apple Developer portal (fastlane Spaceship) — the one step the App
# Store Connect API cannot do. Run it interactively (ssh -t): it prompts for the Apple ID password
# and the 2FA code, never stores them.
#
#   ssh -t root@169.58.29.19 \
#     'sudo -u storefront HOME=/home/storefront ONLY=avito ruby /root/warm-push.rb <apple-id> <TEAMID> [OUTDIR]'
#
# TEAMID: the primary team (5CV985HSCG) issues the BASE bundle ids (no suffix); any other team
# appends ".<teamid lowercase>" to the base, the id that team's installs are signed with.
#
# ONLY=<comma list of app keys> restricts which apps are issued (keys: avito, vk, max). Default: all.
# Use ONLY=avito on the primary team so VK/MAX's live base certs are never re-issued.
#
# Writes push-cert.pem/push-key.pem (+ voip-*.pem where the app has calls) into
# OUTDIR/<TEAMID>/<bundle>/. Then copy them into the relays (paths printed at the end).
#
# Apple ID must be LOWER CASE (Spaceship SRP fails on upper case).

require 'spaceship'
require 'openssl'
require 'fileutils'
require 'io/console'

user    = ARGV[0].to_s.downcase
team    = ARGV[1].to_s
outbase = ARGV[2] || "/tmp/warm-push-out"
abort("usage: warm-push.rb <apple-id> <TEAMID> [OUTDIR]") if user.empty? || team.empty?

PRIMARY_TEAM = "5CV985HSCG"

# Base App IDs (the primary team holds these); per-team installs add ".<teamid lowercase>".
# voip: true only where the relay also delivers calls. Avito is notifications-only (push only).
APPS = {
  "avito" => { base: "com.ruappstore.tgae3dabdfbf29bda189c4", name: "RuStore Avito", voip: false },
  "vk"    => { base: "com.ruappstore.tge7c5f45f42a430d859e4", name: "RuStore VK",    voip: true  },
  "max"   => { base: "com.ruappstore.tg6af5694647af2c44c0d5", name: "RuStore MAX",   voip: true  },
}

only = ENV['ONLY'].to_s.split(',').map { |s| s.strip.downcase }.reject(&:empty?)
only = APPS.keys if only.empty?
unknown = only - APPS.keys
abort("unknown app key(s): #{unknown.join(', ')} (known: #{APPS.keys.join(', ')})") unless unknown.empty?

primary = team.casecmp?(PRIMARY_TEAM)
suffix  = primary ? "" : ".#{team.downcase}"

password = ENV['FASTLANE_PASSWORD'].to_s
password = STDIN.getpass("Apple ID password for #{user}: ") if password.empty?

puts "Signing in to the Apple Developer portal as #{user} (a 2FA code may be asked next)…"
Spaceship::Portal.login(user, password)
Spaceship::Portal.client.team_id = team
puts "Signed in, team #{team}#{primary ? ' (primary — base bundle ids)' : ''}."

def issue(klass, label, bundle, dir)
  # Apple never returns a cert's private key, so a fresh key+CSR is the only way each time.
  csr, pkey = Spaceship::Portal::Certificate.create_certificate_signing_request
  cert = klass.create!(bundle_id: bundle, csr: csr)
  der  = cert.download
  pem  = OpenSSL::X509::Certificate.new(der).to_pem
  File.write(File.join(dir, "#{label}-cert.pem"), pem)
  File.open(File.join(dir, "#{label}-key.pem"), "w", 0o600) { |f| f.write(pkey.to_pem) }
  puts "  #{label}: #{klass.name.split('::').last} created (#{cert.id})"
end

failed = []
issued = []
only.each do |key|
  spec   = APPS.fetch(key)
  bundle = spec[:base] + suffix
  dir    = File.join(outbase, team, bundle)
  if File.exist?(File.join(dir, "push-cert.pem")) && (!spec[:voip] || File.exist?(File.join(dir, "voip-cert.pem")))
    puts "App ID #{bundle}: certs already present in #{dir}, skipping."
    issued << [key, bundle, dir]
    next
  end
  begin
    puts "App ID #{bundle} (#{spec[:name]})…"
    app = Spaceship::Portal.app.find(bundle)
    app ||= Spaceship::Portal.app.create!(bundle_id: bundle, name: spec[:name])
    app.update_service(Spaceship::Portal.app_service.push_notification.on)
    FileUtils.mkdir_p(dir)
    issue(Spaceship::Portal::Certificate::ProductionPush, "push", bundle, dir)
    issue(Spaceship::Portal::Certificate::VoipPush, "voip", bundle, dir) if spec[:voip]
    puts "  -> #{dir}"
    issued << [key, bundle, dir]
  rescue StandardError => e
    puts "  FAILED #{bundle}: #{e.class}: #{e.message}"
    failed << bundle
  end
end
abort("\nSome bundles failed: #{failed.join(', ')} — re-run to retry just those.") unless failed.empty?

puts "\nDONE. Copy into the relays:"
issued.each do |key, bundle, dir|
  case key
  when "avito" then puts "  cp #{dir}/push-*.pem /opt/avitorelay/certs/#{bundle}/ && chown -R avitorelay:avitorelay /opt/avitorelay/certs/#{bundle}   # relay not yet deployed"
  when "vk"    then puts "  cp #{dir}/*.pem /opt/vkrelay/certs/#{bundle}/ && chown -R root:root /opt/vkrelay/certs/#{bundle}"
  when "max"   then puts "  cp #{dir}/*.pem /opt/mxrelay/certs/#{bundle}/ && chown -R mxrelay:mxrelay /opt/mxrelay/certs/#{bundle}"
  end
end
