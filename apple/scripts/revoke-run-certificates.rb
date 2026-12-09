#!/usr/bin/env ruby
# frozen_string_literal: true

# Revokes the Apple Development certificates Xcode made on this runner.
#
# `xcodebuild archive -allowProvisioningUpdates` signs with a development
# certificate, and on a fresh runner it has Apple make a new one every time.
# A team may only hold a few, so releases stopped once they had piled up.
# The runner holds the only copy of the private key, so the certificate is
# of no use once the job is over: revoke it.
#
# Usage: revoke-run-certificates.rb <AuthKey.p8> <key id> <issuer id>
# With DRY_RUN=1 it only prints the keychain's serial numbers.

require "base64"
require "json"
require "net/http"
require "openssl"

def b64(data)
  Base64.urlsafe_encode64(data, padding: false)
end

# An App Store Connect API token: ES256, signed with the API key.
def token(key_path, key_id, issuer)
  key = OpenSSL::PKey::EC.new(File.read(key_path))
  now = Time.now.to_i
  input = [
    { alg: "ES256", kid: key_id, typ: "JWT" },
    { iss: issuer, iat: now, exp: now + 600, aud: "appstoreconnect-v1" }
  ].map { |part| b64(part.to_json) }.join(".")
  # OpenSSL signs in DER; a JWT carries r and s as 32 bytes each.
  der = key.sign(OpenSSL::Digest.new("SHA256"), input)
  r_and_s = OpenSSL::ASN1.decode(der).value.map { |n| n.value.to_s(2).rjust(32, "\0") }.join
  "#{input}.#{b64(r_and_s)}"
end

# Hex serial numbers without leading zeros, as App Store Connect gives them.
def normalize(serial)
  serial.to_s.upcase.sub(/\A0+/, "")
end

# The Apple Development certificates in the runner's keychains.
def keychain_serials
  pems = `security find-certificate -a -c "Apple Development" -p`
  pems.scan(/-----BEGIN CERTIFICATE-----.+?-----END CERTIFICATE-----/m)
      .map { |pem| normalize(OpenSSL::X509::Certificate.new(pem).serial.to_s(16)) }
      .uniq
end

def api(request_class, path, jwt)
  uri = URI("https://api.appstoreconnect.apple.com/v1/#{path}")
  request = request_class.new(uri)
  request["Authorization"] = "Bearer #{jwt}"
  Net::HTTP.start(uri.host, uri.port, use_ssl: true) { |http| http.request(request) }
end

def warn_and_exit(message)
  # A warning, not a failure: the build is uploaded by now.
  puts "::warning::#{message}"
  exit 0
end

serials = keychain_serials
if serials.empty?
  puts "No Apple Development certificate on this runner."
  exit 0
end
if ENV["DRY_RUN"]
  puts "Would revoke: #{serials.join(', ')}"
  exit 0
end

key_path, key_id, issuer = ARGV
abort "usage: #{$PROGRAM_NAME} <AuthKey.p8> <key id> <issuer id>" unless issuer
jwt = token(key_path, key_id, issuer)

response = api(Net::HTTP::Get, "certificates?limit=200&fields[certificates]=name,serialNumber", jwt)
unless response.is_a?(Net::HTTPSuccess)
  warn_and_exit("Couldn't list certificates (HTTP #{response.code}); revoke this run's Apple Development certificate by hand.")
end

team = JSON.parse(response.body).fetch("data")
ours = team.select { |cert| serials.include?(normalize(cert.dig("attributes", "serialNumber"))) }
warn_and_exit("This run's Apple Development certificate isn't in the team's list.") if ours.empty?

ours.each do |cert|
  name = cert.dig("attributes", "name")
  deleted = api(Net::HTTP::Delete, "certificates/#{cert['id']}", jwt)
  if deleted.is_a?(Net::HTTPSuccess)
    puts "Revoked #{name}."
  else
    warn_and_exit("Couldn't revoke #{name} (HTTP #{deleted.code}); revoke it by hand.")
  end
end
