# frozen_string_literal: true

require "rails_helper"

RSpec.describe MapLocationParser do
  let(:public_resolver) { double("Resolver", getaddresses: ["142.250.190.78"]) }

  describe "plain coordinate pairs" do
    it "parses latitude, longitude with whitespace and rounds to 6 decimals" do
      result = described_class.call("  13.5143219 , 144.8065432  ")

      expect(result).to be_success
      expect(result.latitude).to eq(BigDecimal("13.514322"))
      expect(result.longitude).to eq(BigDecimal("144.806543"))
      expect(result.error).to be_nil
    end

    it "parses negative coordinates and zero" do
      result = described_class.call("-33.8688, 151.2093")
      expect(result).to be_success
      expect(result.latitude).to eq(BigDecimal("-33.8688"))
      expect(result.longitude).to eq(BigDecimal("151.2093"))

      zero = described_class.call("0, 0")
      expect(zero).to be_success
      expect(zero.latitude).to eq(BigDecimal("0"))
      expect(zero.longitude).to eq(BigDecimal("0"))
    end

    it "rejects out-of-range coordinates" do
      expect(described_class.call("90.1, 144.8")).not_to be_success
      expect(described_class.call("-91, 144.8")).not_to be_success
      expect(described_class.call("13.5, 180.5")).not_to be_success
      expect(described_class.call("13.5, -181")).not_to be_success
    end

    it "rejects blank, garbage, and oversized inputs" do
      expect(described_class.call("")).not_to be_success
      expect(described_class.call("Tumon Bay, Guam")).not_to be_success
      expect(described_class.call("https://www.google.com/maps/?q=" + ("a" * 2050))).not_to be_success
    end
  end

  describe "direct Google Maps and Apple Maps URLs" do
    it "prefers !3d...!4d... place pin over viewport @lat,lng" do
      url = "https://www.google.com/maps/place/Tumon/@13.500000,144.800000,15z/data=!3m1!4b1!8m2!3d13.514321!4d144.806543"
      result = described_class.call(url)

      expect(result).to be_success
      expect(result.latitude).to eq(BigDecimal("13.514321"))
      expect(result.longitude).to eq(BigDecimal("144.806543"))
    end

    it "parses @lat,lng URLs" do
      result = described_class.call("https://www.google.com/maps/@13.475123,144.749876,17z")

      expect(result).to be_success
      expect(result.latitude).to eq(BigDecimal("13.475123"))
      expect(result.longitude).to eq(BigDecimal("144.749876"))
    end

    it "parses q=, ll=, daddr=, and destination= query parameters" do
      [
        "https://maps.google.com/?q=13.514321,144.806543",
        "https://maps.google.com/?q=loc:13.514321,144.806543",
        "https://www.google.com/maps/dir/?api=1&destination=13.514321,144.806543",
        "https://maps.apple.com/?ll=13.514321,144.806543&q=Tumon+Bay",
        "https://maps.apple.com/?daddr=13.514321,144.806543&q=Tumon+Bay",
        "https://maps.apple.com/place?coordinate=13.514321,144.806543"
      ].each do |url|
        result = described_class.call(url)
        expect(result).to be_success, "Expected #{url} to parse"
        expect(result.latitude).to eq(BigDecimal("13.514321"))
        expect(result.longitude).to eq(BigDecimal("144.806543"))
      end
    end

    it "fails without network calls when a non-short URL has no coordinates" do
      http_client = instance_double(Proc)
      expect(http_client).not_to receive(:call)

      result = described_class.call("https://www.google.com/maps/search/?api=1&query=Tumon+Bay",
        resolver: public_resolver, http_client: http_client)
      expect(result).not_to be_success
    end
  end

  describe "short-link redirect resolution" do
    def redirect_response(location)
      response = Net::HTTPFound.new("1.1", "302", "Found")
      response["location"] = location
      response
    end

    it "resolves maps.app.goo.gl redirects to a Google Maps URL with coordinates and upgrades http to https" do
      http_client = lambda do |uri, resolved_ip:, timeout:|
        expect(uri.scheme).to eq("https")
        expect(uri.port).to eq(443)
        expect(uri.host).to eq("maps.app.goo.gl")
        expect(resolved_ip).to eq("142.250.190.78")
        expect(timeout).to be <= described_class::TIMEOUT_SECONDS
        redirect_response("https://www.google.com/maps/place/UOG/@13.431234,144.800123,17z")
      end

      result = described_class.call("http://maps.app.goo.gl/abc123XYZ",
        resolver: public_resolver, http_client: http_client)

      expect(result).to be_success
      expect(result.latitude).to eq(BigDecimal("13.431234"))
      expect(result.longitude).to eq(BigDecimal("144.800123"))
    end

    it "resolves Apple Maps short share links on maps.apple/p/ and maps.apple.com/p/" do
      apple_resolver = double("Resolver", getaddresses: ["17.253.144.10"])
      %w[https://maps.apple/p/aUAgI3s1A0d https://maps.apple.com/p/aUAgI3s1A0d].each do |short_url|
        http_client = lambda do |uri, resolved_ip:, timeout:|
          expect(uri.scheme).to eq("https")
          expect(resolved_ip).to eq("17.253.144.10")
          expect(timeout).to be <= described_class::TIMEOUT_SECONDS
          redirect_response("https://maps.apple.com/place?coordinate=13.514321,144.806543&name=Tumon")
        end

        result = described_class.call(short_url, resolver: apple_resolver, http_client: http_client)
        expect(result).to be_success, "Expected #{short_url} to resolve"
        expect(result.latitude).to eq(BigDecimal("13.514321"))
        expect(result.longitude).to eq(BigDecimal("144.806543"))
      end
    end

    it "follows multi-hop goo.gl/maps redirects up to 5 hops" do
      hops = 0
      http_client = lambda do |_uri, resolved_ip:, timeout:|
        hops += 1
        if hops == 1
          redirect_response("https://maps.google.com/?cid=12345")
        else
          redirect_response("https://www.google.com/maps/place/Test/data=!3d13.444444!4d144.777777")
        end
      end

      result = described_class.call("https://goo.gl/maps/testPin",
        resolver: public_resolver, http_client: http_client)

      expect(result).to be_success
      expect(hops).to eq(2)
      expect(result.latitude).to eq(BigDecimal("13.444444"))
      expect(result.longitude).to eq(BigDecimal("144.777777"))
    end

    it "stops after 5 hops and returns an error" do
      hops = 0
      http_client = lambda do |_uri, resolved_ip:, timeout:|
        hops += 1
        redirect_response("https://www.google.com/maps/hop/#{hops}")
      end

      result = described_class.call("https://maps.app.goo.gl/infinite",
        resolver: public_resolver, http_client: http_client)

      expect(result).not_to be_success
      expect(hops).to eq(5)
      expect(result.error).to include("Too many redirects")
    end

    it "handles non-redirect responses cleanly" do
      http_client = ->(_uri, resolved_ip:, timeout:) { Net::HTTPOK.new("1.1", "200", "OK") }

      result = described_class.call("https://maps.app.goo.gl/not-found",
        resolver: public_resolver, http_client: http_client)

      expect(result).not_to be_success
    end

    it "rescues malformed HTTP responses and DNS timeouts cleanly without raising" do
      bad_http = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(bad_http)
      allow(bad_http).to receive(:ipaddr=)
      allow(bad_http).to receive(:use_ssl=)
      allow(bad_http).to receive(:open_timeout=)
      allow(bad_http).to receive(:read_timeout=)
      allow(bad_http).to receive(:write_timeout=)
      allow(bad_http).to receive(:ssl_timeout=)
      allow(bad_http).to receive(:max_retries=)
      allow(bad_http).to receive(:start).and_raise(Net::HTTPBadResponse.new("wrong status line"))

      malformed = described_class.call("https://maps.app.goo.gl/malformed", resolver: public_resolver)
      expect(malformed).not_to be_success
      expect(malformed.error).to include("Could not reach the maps service")

      slow_resolver = double("Resolver")
      allow(slow_resolver).to receive(:getaddresses).and_raise(Timeout::Error)
      timed_out = described_class.call("https://maps.app.goo.gl/slow-dns", resolver: slow_resolver)
      expect(timed_out).not_to be_success
      expect(timed_out.error).to include("Timed out")
    end
  end

  describe "SSRF protection and host allowlist" do
    it "rejects arbitrary hosts, lookalike domains, embedded credentials, non-standard ports, and non-HTTP schemes" do
      resolver = double("Resolver")
      expect(resolver).not_to receive(:getaddresses)

      [
        "https://evil.example.com/@13.5,144.8",
        "https://maps.google.com.evil.com/@13.5,144.8",
        "https://maps.apple.evil.com/p/abc",
        "https://169.254.169.254/latest/meta-data/",
        "http://127.0.0.1:3000/@13.5,144.8",
        "https://user:pass@www.google.com/maps/@13.5,144.8",
        "https://maps.app.goo.gl:8443/abc",
        "file:///etc/passwd",
        "javascript:alert(1)"
      ].each do |bad_input|
        result = described_class.call(bad_input, resolver: resolver)
        expect(result).not_to be_success, "Expected #{bad_input} to be rejected"
      end
    end

    it "rejects a short link that redirects to a non-allowlisted host" do
      http_client = lambda do |_uri, resolved_ip:, timeout:|
        response = Net::HTTPFound.new("1.1", "302", "Found")
        response["location"] = "https://internal.example.com/@13.5,144.8"
        response
      end

      result = described_class.call("https://maps.app.goo.gl/ssrf",
        resolver: public_resolver, http_client: http_client)

      expect(result).not_to be_success
      expect(result.error).to include("Only Google Maps and Apple Maps")
    end

    it "rejects private, loopback, link-local, CGNAT, NAT64, 6to4, documentation, and IPv4-mapped/compatible IPv6 addresses" do
      http_client = instance_double(Proc)
      expect(http_client).not_to receive(:call)

      %w[
        127.0.0.1
        10.0.0.5
        172.16.0.1
        192.168.1.1
        169.254.169.254
        100.64.0.1
        0.0.0.0
        ::1
        ::127.0.0.1
        ::10.0.0.1
        fe80::1
        fc00::1
        fd12:3456::1
        fec0::1
        ff02::1
        ::ffff:127.0.0.1
        ::ffff:10.0.0.1
        ::ffff:169.254.169.254
        ::ffff:0:0:1
        64:ff9b::7f00:1
        64:ff9b:1::1
        2002:7f00:1::1
        2001:db8::1
        3fff::1
      ].each do |private_ip|
        resolver = double("Resolver", getaddresses: [private_ip])
        result = described_class.call("https://maps.app.goo.gl/private",
          resolver: resolver, http_client: http_client)

        expect(result).not_to be_success, "Expected #{private_ip} to be blocked"
        expect(result.error).to include("restricted network address")
      end
    end
  end
end
