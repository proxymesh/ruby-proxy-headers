# frozen_string_literal: true

require 'delegate'
require 'uri'
require_relative '../ruby_proxy_headers'

begin
  require 'typhoeus'
rescue LoadError => e
  raise LoadError, "typhoeus ~> 1.7 is required for ruby_proxy_headers/typhoeus (#{e.message})"
end

module RubyProxyHeaders
  # Typhoeus adapter using libcurl's proxy-header list.
  #
  # Typhoeus 1.7 / Ethon 0.19 expose +:proxyheader+ (`CURLOPT_PROXYHEADER`) and
  # +:headeropt+ (`CURLOPT_HEADEROPT`). With +headeropt: :separate+, those
  # headers are sent only to the proxy. On HTTPS that is the CONNECT request.
  # +:headers+ stay on the tunneled origin request.
  #
  # libcurl records the CONNECT response as the first header block of
  # +response_headers+ and the origin response after it. Typhoeus's
  # +response.headers+ is only the last block. On HTTPS through a proxy,
  # +proxy_response_headers+ is that first block when its status is 2xx.
  #
  # @example
  #   response = RubyProxyHeaders::Typhoeus.get(
  #     'https://api.ipify.org?format=json',
  #     proxy: 'http://user:pass@proxy.example.com:31280',
  #     proxy_headers: { 'X-ProxyMesh-Country' => 'US' }
  #   )
  #   puts response.proxy_response_headers['X-ProxyMesh-IP']
  module Typhoeus
    # Parses the numeric status code from an HTTP status line in a CONNECT header block.
    HTTP_STATUS = %r{\AHTTP/\d+(?:\.\d+)?\s+(\d{3})\b}i
    HTTP_SCHEMES = %w[http https].freeze
    HTTP_PROTOCOLS = %i[http https].freeze

    class << self
      # GET via Typhoeus with proxy headers sent only on CONNECT.
      def get(url, proxy:, proxy_headers: {}, **options)
        request(:get, url, proxy: proxy, proxy_headers: proxy_headers, **options)
      end

      # POST via Typhoeus with proxy headers sent only on CONNECT.
      def post(url, proxy:, proxy_headers: {}, body: nil, **options)
        request(:post, url, proxy: proxy, proxy_headers: proxy_headers, body: body, **options)
      end

      # Runs a Typhoeus request and parses proxy response headers from the CONNECT block.
      def request(method, url, proxy:, proxy_headers: {}, **options)
        validate_http_url!(url)
        typhoeus_options = options.merge(proxy: proxy, method: method)
        typhoeus_options[:protocols] = HTTP_PROTOCOLS
        typhoeus_options[:redir_protocols] = HTTP_PROTOCOLS
        unless proxy_headers.empty?
          lines = proxy_headers.map do |name, value|
            RubyProxyHeaders.validate_header!(name, value)
            "#{name}: #{value}"
          end
          # The Slist has to stay in the options Typhoeus keeps. libcurl does not
          # copy CURLOPT_PROXYHEADER, and Ethon clears its own reference on reset.
          typhoeus_options[:proxyheader] = ::Ethon::Curl::Slist.new(::Ethon::Curl::Slist.build(lines))
          typhoeus_options[:headeropt] = :separate
        end

        response = ::Typhoeus::Request.new(url, typhoeus_options).run
        ProxyResponse.new(response, connect_headers(response, url, proxy))
      end

      private

      def validate_http_url!(url)
        scheme = URI.parse(url.to_s).scheme.to_s.downcase
        return if HTTP_SCHEMES.include?(scheme)

        raise ArgumentError, "URL scheme must be http or https, got #{scheme.inspect}"
      rescue URI::InvalidURIError
        raise ArgumentError, 'URL scheme must be http or https'
      end

      def connect_headers(response, url, proxy)
        blocks = response.response_headers.to_s.split(/\r?\n\r?\n/).map(&:strip).select do |part|
          part.start_with?('HTTP/')
        end
        block = blocks.first
        return HeaderMap.new unless proxy_connect_block?(block, blocks.size, url, proxy)

        headers = HeaderMap.new
        block.each_line do |line|
          stripped = line.strip
          next if stripped.empty? || stripped.start_with?('HTTP/')

          name, value = stripped.split(':', 2)
          next if name.nil? || value.nil?

          name = name.strip
          value = value.strip
          headers[name] = headers.key?(name) ? "#{headers[name]}, #{value}" : value
        end
        headers
      end

      # Some proxies send "200 OK" rather than "200 Connection established".
      # The CONNECT block is the first of at least two when the origin responded.
      def proxy_connect_block?(block, block_count, url, proxy)
        return false if block.nil? || proxy.nil? || block_count < 2
        return false unless URI.parse(url.to_s).scheme == 'https'

        code = block.lines.first.to_s[HTTP_STATUS, 1]
        code.to_i.between?(200, 299)
      rescue URI::InvalidURIError
        false
      end
    end

    # Typhoeus response plus the CONNECT response headers.
    class ProxyResponse < SimpleDelegator
      attr_reader :proxy_response_headers

      def initialize(response, proxy_headers)
        super(response)
        @proxy_response_headers = proxy_headers
      end
    end
  end
end
