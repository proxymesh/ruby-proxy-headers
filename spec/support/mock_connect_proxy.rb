# frozen_string_literal: true

require 'openssl'
require 'socket'

# Local HTTP proxy and TLS origin. Specs use these to see the CONNECT request
# and the tunneled origin request on the wire.
module MockConnect
  module_function

  def self_signed_cert
    key = OpenSSL::PKey::EC.generate('prime256v1')
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=127.0.0.1')
    cert.not_before = Time.now - 3600
    cert.not_after = Time.now + 3600
    cert.public_key = key
    factory = OpenSSL::X509::ExtensionFactory.new
    factory.subject_certificate = cert
    factory.issuer_certificate = cert
    cert.add_extension(factory.create_extension('basicConstraints', 'CA:FALSE', true))
    cert.add_extension(factory.create_extension('subjectAltName', 'IP:127.0.0.1', false))
    cert.sign(key, OpenSSL::Digest.new('SHA256'))
    [cert, key]
  end

  class Origin
    attr_reader :port, :request, :error

    def initialize
      @request = nil
      @error = nil
      @tcp = TCPServer.new('127.0.0.1', 0)
      @port = @tcp.addr[1]
      cert, key = MockConnect.self_signed_cert
      context = OpenSSL::SSL::SSLContext.new
      context.cert = cert
      context.key = key
      context.verify_mode = OpenSSL::SSL::VERIFY_NONE
      @ssl = OpenSSL::SSL::SSLServer.new(@tcp, context)
      @thread = Thread.new { accept_loop }
    end

    def stop
      @tcp.close
    rescue IOError
      nil
    ensure
      @thread.join(1)
      @thread.kill if @thread.alive?
    end

    private

    def accept_loop
      loop do
        client = @ssl.accept
        handle(client)
      end
    rescue IOError, Errno::EBADF, OpenSSL::SSL::SSLError
      nil
    rescue StandardError => e
      @error = e
    end

    def handle(client)
      data = +''
      data << client.readpartial(4096) until data.include?("\r\n\r\n")
      @request = data
      body = 'origin-ok'
      client.write(
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n" \
        "Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
      )
    rescue IOError, Errno::ECONNRESET, OpenSSL::SSL::SSLError
      nil
    ensure
      client&.close
    end
  end

  class Proxy
    attr_reader :port, :connect_request, :error

    def initialize(extra_connect_headers: {})
      @connect_request = nil
      @error = nil
      @extra_connect_headers = extra_connect_headers
      @tcp = TCPServer.new('127.0.0.1', 0)
      @port = @tcp.addr[1]
      @thread = Thread.new { accept_loop }
    end

    def stop
      @tcp.close
    rescue IOError
      nil
    ensure
      @thread.join(1)
      @thread.kill if @thread.alive?
    end

    private

    def accept_loop
      loop do
        client = @tcp.accept
        handle(client)
      end
    rescue IOError, Errno::EBADF
      nil
    rescue StandardError => e
      @error = e
    end

    def handle(client)
      upstream = nil
      head, rest = read_head(client)
      @connect_request = head
      client.write(connect_response(head))
      host, port = connect_target(head)
      upstream = TCPSocket.new(host, port)
      upstream.write(rest) unless rest.empty?
      splice(client, upstream)
    rescue StandardError => e
      @error = e
    ensure
      upstream&.close
      client&.close
    end

    def connect_response(head)
      country = head[/^X-ProxyMesh-Country:\s*(.+)$/i, 1]
      response = +"HTTP/1.1 200 Connection established\r\nX-ProxyMesh-IP: 203.0.113.10\r\n"
      response << "X-ProxyMesh-Country-Echo: #{country.strip}\r\n" if country
      @extra_connect_headers.each do |name, value|
        response << "#{name}: #{value}\r\n"
      end
      response << "\r\n"
      response
    end

    def read_head(sock)
      data = +''
      data << sock.readpartial(1024) until data.include?("\r\n\r\n")
      head, rest = data.split("\r\n\r\n", 2)
      [head, rest.to_s]
    end

    def connect_target(head)
      target = head.lines.first.to_s.split[1].to_s
      host, _, port = target.rpartition(':')
      [host, Integer(port)]
    end

    def splice(left, right)
      threads = [Thread.new { copy(left, right) }, Thread.new { copy(right, left) }]
      threads.each do |thread|
        thread.join
      rescue StandardError
        nil
      end
    end

    def copy(src, dst)
      IO.copy_stream(src, dst)
    rescue IOError, SystemCallError
      nil
    ensure
      begin
        dst.close
      rescue IOError, SystemCallError
        nil
      end
    end
  end

  # HTTPS proxy. Records the first TCP byte (a TLS handshake is 0x16) and the
  # CONNECT request after the proxy TLS handshake. Bytes after the CONNECT
  # response are forwarded raw because net-http continues the origin handshake
  # on the underlying socket. Pass nested: true to keep the client TLS session
  # after CONNECT, which is what HTTP.rb does when the proxy socket is TLS.
  class TlsProxy
    attr_reader :port, :connect_request, :first_byte, :error

    def initialize(nested: false)
      @connect_request = nil
      @first_byte = nil
      @error = nil
      @nested = nested
      @tcp = TCPServer.new('127.0.0.1', 0)
      @port = @tcp.addr[1]
      @context = nil
      @thread = Thread.new { accept_loop }
    end

    def stop
      @tcp.close
    rescue IOError
      nil
    ensure
      @thread.join(1)
      @thread.kill if @thread.alive?
    end

    private

    def accept_loop
      loop do
        client = @tcp.accept
        handle(client)
      end
    rescue IOError, Errno::EBADF
      nil
    rescue StandardError => e
      @error = e
    end

    def handle(client)
      peeked = client.recv(1, Socket::MSG_PEEK)
      @first_byte = peeked.bytes.first
      cert, key = MockConnect.self_signed_cert
      context = OpenSSL::SSL::SSLContext.new
      context.cert = cert
      context.key = key
      ssl = OpenSSL::SSL::SSLSocket.new(client, context)
      ssl.sync_close = false
      ssl.accept
      head = +''
      while (line = ssl.gets)
        head << line
        break if ["\r\n", "\n"].include?(line)
      end
      @connect_request = head
      ssl.write(
        "HTTP/1.1 200 Connection established\r\nX-ProxyMesh-IP: 203.0.113.9\r\n\r\n"
      )
      target = head.lines.first.to_s.split[1].to_s
      host, _, port = target.rpartition(':')
      upstream = TCPSocket.new(host, Integer(port))
      splice_raw(@nested ? ssl : client, upstream)
    rescue StandardError => e
      @error ||= e
    ensure
      client&.close
    end

    def splice_raw(left, right)
      threads = [Thread.new { copy_raw(left, right) }, Thread.new { copy_raw(right, left) }]
      threads.each do |thread|
        thread.join
      rescue StandardError
        nil
      end
    end

    def copy_raw(src, dst)
      IO.copy_stream(src, dst)
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      nil
    ensure
      begin
        dst.close
      rescue IOError, SystemCallError
        nil
      end
    end
  end
end
