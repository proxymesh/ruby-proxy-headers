# frozen_string_literal: true

require 'spec_helper'
require 'ruby_proxy_headers/typhoeus'
require 'timeout'
require 'tmpdir'
require_relative 'support/mock_connect_proxy'

RSpec.describe RubyProxyHeaders::Typhoeus do
  let(:proxy) { 'http://127.0.0.1:9' }

  def header_response(*blocks)
    ::Typhoeus::Response.new(
      response_code: 200,
      response_headers: blocks.join("\r\n\r\n"),
      response_body: 'origin-ok'
    )
  end

  describe '.request' do
    it 'sends proxy headers on a separate list and reads the CONNECT block' do
      response = header_response(
        "HTTP/1.1 200 Connection established\r\nX-ProxyMesh-IP: 203.0.113.10",
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nX-ProxyMesh-IP: from-origin"
      )
      captured = nil
      allow(::Typhoeus::Request).to receive(:new) do |_url, options|
        captured = options
        instance_double(::Typhoeus::Request, run: response)
      end

      result = described_class.get(
        'https://example.test/resource',
        proxy: proxy,
        proxy_headers: { 'X-ProxyMesh-Country' => 'US' },
        headers: { 'X-App-Secret' => 'should-not-leak' }
      )

      expect(captured[:proxy]).to eq(proxy)
      expect(captured[:method]).to eq(:get)
      expect(captured[:protocols]).to eq(%i[http https])
      expect(captured[:redir_protocols]).to eq(%i[http https])
      expect(captured[:headeropt]).to eq(:separate)
      expect(captured[:headers]).to include('X-App-Secret' => 'should-not-leak')
      expect(captured[:proxyheader]).to be_a(::Ethon::Curl::Slist)
      expect(captured[:proxyheader].to_a).to eq(['X-ProxyMesh-Country: US'])
      expect(result.code).to eq(200)
      expect(result.proxy_response_headers['X-ProxyMesh-IP']).to eq('203.0.113.10')
      expect(result.proxy_response_headers['x-proxymesh-ip']).to eq('203.0.113.10')
      expect(result.headers['X-ProxyMesh-IP']).to eq('from-origin')
    end

    it 'reads a leading 200 OK block as the CONNECT response on HTTPS' do
      response = header_response(
        "HTTP/1.1 200 OK\r\nX-ProxyMesh-IP: 203.0.113.4",
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain"
      )
      allow(::Typhoeus::Request).to receive(:new) do |_url, _options|
        instance_double(::Typhoeus::Request, run: response)
      end

      result = described_class.get(
        'https://example.test/resource',
        proxy: proxy,
        proxy_headers: {}
      )

      expect(result.proxy_response_headers['X-ProxyMesh-IP']).to eq('203.0.113.4')
    end

    it 'does not treat a single origin response as proxy headers' do
      response = header_response("HTTP/1.1 200 OK\r\nContent-Type: text/plain")
      allow(::Typhoeus::Request).to receive(:new) do |_url, options|
        expect(options).not_to have_key(:proxyheader)
        expect(options).not_to have_key(:headeropt)
        instance_double(::Typhoeus::Request, run: response)
      end

      result = described_class.get('http://example.test/', proxy: proxy, proxy_headers: {})

      expect(result.proxy_response_headers).to eq({})
    end

    it 'rejects proxy header values that contain CR, LF, or NUL' do
      expect(::Typhoeus::Request).not_to receive(:new)

      expect do
        described_class.get(
          'https://example.test/',
          proxy: proxy,
          proxy_headers: { 'X-ProxyMesh-Country' => "US\r\nX-Injected: yes" }
        )
      end.to raise_error(ArgumentError, /header value.*invalid/)
    end

    it 'rejects file URLs before Typhoeus runs' do
      expect(::Typhoeus::Request).not_to receive(:new)

      expect do
        described_class.get('file:///etc/passwd', proxy: proxy, proxy_headers: {})
      end.to raise_error(ArgumentError, /scheme/i)
    end

    it 'rejects non-HTTP schemes before Typhoeus runs' do
      expect(::Typhoeus::Request).not_to receive(:new)

      expect do
        described_class.get('dict://127.0.0.1:9/', proxy: proxy, proxy_headers: {})
      end.to raise_error(ArgumentError, /scheme/i)
    end
  end

  describe 'local CONNECT proxy' do
    around do |example|
      WebMock.disable! if defined?(WebMock)
      example.run
    ensure
      if defined?(WebMock)
        WebMock.enable!
        WebMock.disable_net_connect!
      end
    end

    it 'sends proxy headers only on CONNECT and returns X-ProxyMesh-IP' do
      origin = MockConnect::Origin.new
      proxy_server = MockConnect::Proxy.new

      result = Timeout.timeout(10) do
        described_class.get(
          "https://127.0.0.1:#{origin.port}/tunnel",
          proxy: "http://127.0.0.1:#{proxy_server.port}",
          proxy_headers: { 'X-ProxyMesh-Country' => 'US' },
          headers: { 'X-App-Secret' => 'should-not-leak' },
          ssl_verifypeer: false,
          ssl_verifyhost: 0,
          http_version: :httpv1_1, # rubocop:disable Naming/VariableNumber -- Typhoeus option name
          timeout: 5
        )
      end

      connect = proxy_server.connect_request.to_s
      origin_request = origin.request.to_s

      expect(connect).to start_with('CONNECT 127.0.0.1:')
      expect(connect).to include('X-ProxyMesh-Country: US')
      expect(connect).not_to include('X-App-Secret')
      expect(origin_request).to include('X-App-Secret: should-not-leak')
      expect(origin_request).not_to include('X-ProxyMesh-Country')
      expect(result.code).to eq(200)
      expect(result.body).to eq('origin-ok')
      expect(result.proxy_response_headers['X-ProxyMesh-IP']).to eq('203.0.113.10')
      expect(result.proxy_response_headers['X-ProxyMesh-Country-Echo']).to eq('US')
      expect(result.headers['X-ProxyMesh-IP']).to be_nil
      expect(proxy_server.error).to be_nil
      expect(origin.error).to be_nil
    ensure
      proxy_server&.stop
      origin&.stop
    end

    it 'does not read a local file when the URL is file://' do
      proxy_server = MockConnect::Proxy.new
      secret = File.join(Dir.tmpdir, "ruby-proxy-headers-#{Process.pid}.txt")
      File.write(secret, 'local-secret')

      expect do
        Timeout.timeout(3) do
          described_class.get(
            "file://#{secret}",
            proxy: "http://127.0.0.1:#{proxy_server.port}",
            proxy_headers: {},
            timeout: 2
          )
        end
      end.to raise_error(ArgumentError, /scheme/i)
      expect(proxy_server.connect_request).to be_nil
    ensure
      File.delete(secret) if secret && File.exist?(secret)
      proxy_server&.stop
    end
  end
end
