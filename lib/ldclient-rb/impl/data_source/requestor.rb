require "ldclient-rb/impl/model/serialization"
require "ldclient-rb/impl/util"
require "ldclient-rb/impl/data_system/http_config_options"

require "concurrent/atomics"
require "json"
require "uri"
require "http"

module LaunchDarkly
  module Impl
    module DataSource
      class UnexpectedResponseError < StandardError
        def initialize(status)
          @status = status
          super("HTTP error #{status}")
        end

        def status
          @status
        end
      end

      class Requestor
        CacheEntry = Struct.new(:etag, :body)

        def initialize(sdk_key, config)
          @sdk_key = sdk_key
          @config = config
          @http_config = DataSystem::HttpConfigOptions.new(
            base_uri: config.base_uri,
            socket_factory: config.socket_factory,
            read_timeout: config.read_timeout,
            connect_timeout: config.connect_timeout
          )
          @http_client = Impl::Util.new_http_client(@http_config)
            .use(:auto_inflate)
            .headers("Accept-Encoding" => "gzip")
          @cache = @config.cache_store
        end

        def request_all_data()
          request_all_data_with_headers.first
        end

        #
        # Requests the full data set, also returning the headers of the response it was retrieved from.
        #
        # @return [Array(Hash, HTTP::Headers)]
        #
        def request_all_data_with_headers
          body, headers, commit_cache = make_request("/sdk/latest-all")
          all_data = JSON.parse(body, symbolize_names: true)
          store_data = Impl::Model.make_all_store_data(all_data, @config.logger)
          # Cache the response only after the SDK accepts it. If the SDK cached a rejected
          # response, the next poll would get a 304 and serve the rejected response again.
          commit_cache.call
          [store_data, headers]
        end

        def stop
          begin
            @http_client.close
          rescue
          end
        end

        private

        #
        # @return [Array(String, HTTP::Headers, Proc)] the body, the response headers, and a
        #   proc that writes the response to the cache
        #
        def make_request(path)
          uri = URI(
            Util.add_payload_filter_key(@http_config.base_uri + path, @config)
          )
          headers = {}
          Impl::Util.default_http_headers(@sdk_key, @config).each { |k, v| headers[k] = v }
          headers["Connection"] = "keep-alive"
          cached = @cache.read(uri)
          unless cached.nil?
            headers["If-None-Match"] = cached.etag
          end
          response = @http_client.request("GET", uri, headers: headers)
          status = response.status.code
          # The persistent connection can be reused only after the body is fully read.
          # If reading the body fails, close the connection so that the next request opens a new one.
          # A 304 response has no body, but its Content-Length can give the size of the unchanged payload.
          # The HTTP client then waits for that many bytes until the read times out, so do not read the body.
          if status == 304 && response.content_length.to_i > 0
            close_http_client
            body = ""
          else
            begin
              body = response.to_s
            rescue StandardError
              close_http_client
              raise
            end
          end
          @config.logger.debug { "[LDClient] Got response from uri: #{uri}\n\tstatus code: #{status}\n\theaders: #{response.headers.to_h}\n\tbody: #{body}" }
          commit_cache = -> {}
          if status == 304 && !cached.nil?
            body = cached.body
          else
            @cache.delete(uri)
            if status < 200 || status >= 300
              raise UnexpectedResponseError.new(status)
            end
            body = fix_encoding(body, response.headers["content-type"])
            etag = response.headers["etag"]
            commit_cache = -> { @cache.write(uri, CacheEntry.new(etag, body)) } unless etag.nil?
          end
          [body, response.headers, commit_cache]
        end

        def close_http_client
          @http_client.close
        rescue StandardError
          # Ignored
        end

        def fix_encoding(body, content_type)
          return body if content_type.nil?
          media_type, charset = parse_content_type(content_type)
          return body if charset.nil?
          body.force_encoding(Encoding::find(charset)).encode(Encoding::UTF_8)
        end

        def parse_content_type(value)
          return [nil, nil] if value.nil? || value == ''
          parts = value.split(/; */)
          return [value, nil] if parts.count < 2
          charset = nil
          parts.each do |part|
            fields = part.split('=')
            if fields.count >= 2 && fields[0] == 'charset'
              charset = fields[1]
              break
            end
          end
          [parts[0], charset]
        end
      end
    end
  end
end

