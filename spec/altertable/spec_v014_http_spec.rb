# frozen_string_literal: true

require "spec_helper"
require "socket"

RSpec.describe Altertable::Client, "spec v0.14.0 HTTP contract" do
  def fixture(name)
    JSON.parse(File.read(File.expand_path("../../specs/product-analytics/fixtures/#{name}.json", __dir__)))
  end

  # Observe the actual HTTP request after each supported adapter serializes it.
  # Bind an ephemeral loopback port; do not require a separate mock container.
  def capture_requests(count, status: 200, response: { ok: true })
    server = TCPServer.new("127.0.0.1", 0)
    requests = []
    worker = Thread.new do
      count.times do
        socket = server.accept
        begin
          request_line = socket.gets
          headers = {}
          while (line = socket.gets) && line != "\r\n"
            key, value = line.split(":", 2)
            headers[key.downcase] = value.strip
          end
          body = socket.read(Integer(headers.fetch("content-length")))
          requests << { path: request_line.split[1], headers: headers, body: JSON.parse(body) }
          json = JSON.generate(response)
          socket.write("HTTP/1.1 #{status} Result\r\nContent-Type: application/json\r\nContent-Length: #{json.bytesize}\r\nConnection: close\r\n\r\n#{json}")
        ensure
          socket.close
        end
      end
    end
    yield "http://127.0.0.1:#{server.addr[1]}"
    raise "Loopback server did not receive #{count} requests" unless worker.join(5)

    worker.value
    expect(requests.length).to eq(count)
    requests.each do |request|
      expect(request[:headers]["x-api-key"]).to eq("fixture-bound-key")
      expect(request[:headers]["content-type"]).to include("application/json")
    end
    requests
  ensure
    worker&.kill if worker&.alive?
    worker&.join
    server&.close
  end

  %i[net_http faraday httpx].each do |adapter|
    context "with #{adapter}", adapter: adapter do
      def new_client(base_url, mode = :product)
        described_class.new("fixture-bound-key", base_url: base_url, adapter: self.class.metadata[:adapter],
                           mode: mode, environment: "ignored", proxy: false)
      end

      it "matches the raw audience batch fixture without changing caller data" do
        data = fixture("audience_raw_batch")
        original = Marshal.load(Marshal.dump(data["input"]))
        requests = capture_requests(1) { |url| new_client(url, :audience).track(data["input"]) }
        expect(requests.first[:path]).to eq("/track")
        expect(requests.first[:body]).to eq(data["output"]["payloads"])
        expect(data["input"]).to eq(original)
      end

      it "preserves server context from the public audience track fixture and ignores identity calls" do
        data = fixture("audience_track_basic")
        input = data["input"]
        expected = data["output"]["payload"].merge("properties" => input["properties"])
        requests = capture_requests(1) do |url|
          client = new_client(url, :audience)
          expect(client.identify({})).to be_nil
          expect(client.alias([])).to be_nil
          client.track(input)
        end
        expect(requests.first[:body]).to eq(expected)
        expect(input).to eq(fixture("audience_track_basic")["input"])
      end

      it "omits deprecated routing fields for track, identify, and alias while preserving business fields" do
        data = fixture("environment_deprecation")
        input = data["input"]
        original = Marshal.load(Marshal.dump(input))
        traits = { "environment" => "business-trait" }
        requests = capture_requests(3) do |url|
          client = new_client(url)
          client.track(input)
          client.identify([{ "user_id" => "user", "environment" => "ignored", "traits" => traits }])
          client.alias([{ "distinct_id" => "old", "new_user_id" => "new", "environment" => "ignored" }])
        end
        expected = data["output"]["payload"].merge("properties" => {
          "$lib" => "altertable-ruby", "$lib_version" => Altertable::VERSION
        }.merge(input["properties"]))
        expect(requests.first[:body]).to eq(expected)
        expect(requests.map { |request| request[:path] }).to eq(%w[/track /identify /alias])
        requests.each do |request|
          records = request[:body].is_a?(Array) ? request[:body] : [request[:body]]
          records.each do |record|
            expect(record).not_to have_key("environment")
          end
        end
        expect(requests[1][:body].first["traits"]).to eq(traits)
        expect(input).to eq(original)
      end

      it "passes 101 server records through as one ordered request" do
        input = Array.new(101) { |index| { "event" => "Event #{index}", "distinct_id" => "user" } }
        requests = capture_requests(1) { |url| new_client(url).track(input) }
        expect(requests.first[:body].map { |record| record["event"] }).to eq(input.map { |record| record["event"] })
      end

      it "surfaces environment-not-found normally without retrying with a deprecated environment" do
        callback = []
        requests = capture_requests(1, status: 422, response: { error: "environment-not-found", message: "Key is unbound" }) do |url|
          client = described_class.new("fixture-bound-key", base_url: url, adapter: adapter, proxy: false,
                                       environment: "staging", on_error: ->(error) { callback << error })
          expect { client.track("Rejected", "user") }.to raise_error(Altertable::ApiError) { |error|
            expect(error.status).to eq(422)
            expect(error.details["error"]).to eq("environment-not-found")
          }
        end
        expect(requests.first[:body]).not_to have_key("environment")
        expect(callback.length).to eq(1)
      end
    end
  end
end
