# frozen_string_literal: true

# HTTParty for a server address a user typed in. It must not point Sure at internal services, so
# each request checks the address, then connects to exactly what was checked. Pass
# guarded_request_options(url) to every request.
module GuardedHttparty
  extend ActiveSupport::Concern
  include ProxiedHttparty

  class BlockedUrlError < StandardError
    # :invalid, :scheme, :https_required or :disallowed_address
    attr_reader :reason

    def initialize(reason)
      @reason = reason
      super("URL not allowed: #{reason}")
    end
  end

  # Always blocked besides link-local: unspecified, multicast and reserved
  # addresses, and cloud metadata endpoints outside the link-local range
  # (AWS IPv6 in fc00::/7, Alibaba Cloud in the CGNAT range).
  ALWAYS_BLOCKED_NETWORKS = %w[
    0.0.0.0/8 224.0.0.0/4 240.0.0.0/4 ::/128 ff00::/8
    fd00:ec2::254/128 100.100.100.200/32
  ].map { |range| IPAddr.new(range) }.freeze
  # Blocked on managed instances besides loopback and private ranges:
  # carrier-grade NAT, IETF protocol assignments and benchmarking ranges.
  MANAGED_BLOCKED_NETWORKS = %w[100.64.0.0/10 192.0.0.0/24 198.18.0.0/15].map { |range| IPAddr.new(range) }.freeze

  # Connects to the address that ensure_allowed_url! checked instead of
  # resolving the host a second time, so DNS rebinding cannot swap in an
  # internal address. TLS (SNI, certificate) and the Host header still use
  # the hostname. Through the resolved proxy, https requests are pinned too
  # (Net::HTTP sends CONNECT to the pinned address); plain http requests
  # skip the proxy (see guarded_request_options).
  class PinnedConnectionAdapter < ProxiedHttparty::ConnectionAdapter
    def connection
      http = super
      pinned_address = options.dig(:connection_adapter_options, :ipaddr)
      http.ipaddr = pinned_address if pinned_address
      http
    end
  end

  private
    # Checks the URL, then pins the connection to one of the checked
    # addresses; each retry moves on to the next one, like the resolver
    # fallback of an unpinned connection. No redirects: a redirect target
    # would bypass the check. A proxy would resolve a plain http host itself,
    # so plain http (self-hosted only) connects directly.
    def guarded_request_options(url, attempt: 0)
      addresses = ensure_allowed_url!(url)
      options = {
        follow_redirects: false,
        connection_adapter: PinnedConnectionAdapter,
        connection_adapter_options: { ipaddr: addresses[attempt % addresses.size] }
      }
      options[:http_proxyaddr] = nil if URI.parse(url.to_s).scheme == "http"
      options
    end

    # Link-local covers cloud metadata endpoints (169.254.169.254) and is
    # never a valid address. Managed instances additionally block loopback and
    # private networks; self-hosters may run the server on their own network,
    # so those stay allowed there.
    #
    # Returns the checked addresses, IPv4 first. With resolve: false only an
    # IP literal host is checked. Raises BlockedUrlError, or SocketError when
    # the lookup fails.
    def ensure_allowed_url!(url, resolve: true)
      uri = URI.parse(url.to_s)
      raise BlockedUrlError.new(:scheme) unless uri.is_a?(URI::HTTP) && uri.host.present?
      raise BlockedUrlError.new(:https_required) if managed_mode? && uri.scheme != "https"

      addresses = resolve ? resolve_addresses(uri.hostname) : ip_literal_addresses(uri.hostname)
      raise SocketError, "Host could not be resolved" if resolve && addresses.empty?
      raise BlockedUrlError.new(:disallowed_address) if addresses.any? { |address| disallowed_address?(address) }

      # IPv4-mapped IPv6 addresses connect as plain IPv4. Prefer IPv4: many
      # self-hosted Docker setups have no IPv6 route.
      addresses.map { |address| normalize_address(address) }.uniq
        .sort_by.with_index { |address, index| [ IPAddr.new(address).ipv4? ? 0 : 1, index ] }
    rescue URI::InvalidURIError
      raise BlockedUrlError.new(:invalid)
    end

    # Uses the system resolver, like the HTTP request itself (mDNS, hosts file).
    def resolve_addresses(host)
      Addrinfo.getaddrinfo(host, nil, nil, :STREAM).map(&:ip_address).uniq
    end

    def normalize_address(address)
      ip = IPAddr.new(address)
      ip.ipv4_mapped? ? ip.native.to_s : address
    end

    def ip_literal_addresses(host)
      IPAddr.new(host)
      [ host ]
    rescue IPAddr::InvalidAddressError
      []
    end

    def disallowed_address?(address)
      ip = NetworkAddress.embedded_ipv4(IPAddr.new(address))
      return true if ip.link_local? || ALWAYS_BLOCKED_NETWORKS.any? { |network| network.include?(ip) }
      return false unless managed_mode?

      ip.loopback? || ip.private? || MANAGED_BLOCKED_NETWORKS.any? { |network| network.include?(ip) }
    rescue IPAddr::InvalidAddressError
      true
    end

    def managed_mode?
      Rails.application.config.app_mode.managed?
    end
end
