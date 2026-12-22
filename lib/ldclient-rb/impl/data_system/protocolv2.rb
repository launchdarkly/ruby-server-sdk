require 'json'
require 'ldclient-rb/interfaces/data_system'

module LaunchDarkly
  module Impl
    module DataSystem
      module ProtocolV2
        #
        # This module contains the protocol definitions and data types for the
        # LaunchDarkly data system version 2 (FDv2).
        #

        SUPPORTED_KINDS = [
          LaunchDarkly::Interfaces::DataSystem::ObjectKind::FLAG,
          LaunchDarkly::Interfaces::DataSystem::ObjectKind::SEGMENT,
        ].freeze

        #
        # Returns true if put-object or delete-object data names a kind this SDK
        # does not support. Such objects are ignored so that payloads carrying
        # newer kinds can still be applied.
        #
        # @param data [Hash] The hash representation of the event data, with a String kind
        # @return [Boolean]
        #
        def self.unsupported_kind?(data)
          !SUPPORTED_KINDS.include?(data[:kind])
        end

        #
        # DeleteObject specifies the deletion of a particular object.
        #
        class DeleteObject
          # @return [Integer] The version
          attr_reader :version

          # @return [String] The object kind ({LaunchDarkly::Interfaces::DataSystem::ObjectKind})
          attr_reader :kind

          # @return [Symbol] The key
          attr_reader :key

          #
          # @param version [Integer] The version
          # @param kind [String] The object kind ({LaunchDarkly::Interfaces::DataSystem::ObjectKind})
          # @param key [Symbol] The key
          #
          def initialize(version:, kind:, key:)
            @version = version
            @kind = kind
            @key = key
          end

          #
          # Returns the event name.
          #
          # @return [Symbol]
          #
          def name
            LaunchDarkly::Interfaces::DataSystem::EventName::DELETE_OBJECT
          end

          #
          # Serializes the DeleteObject to a JSON-compatible hash.
          #
          # @return [Hash]
          #
          def to_h
            {
              version: @version,
              kind: @kind,
              key: @key,
            }
          end

          #
          # Deserializes a DeleteObject from a JSON-compatible hash.
          #
          # @param data [Hash] The hash representation
          # @return [DeleteObject]
          # @raise [ArgumentError] if required fields are missing
          #
          def self.from_h(data)
            version = data[:version]
            kind = data[:kind]
            key = data[:key]

            raise ArgumentError, "Missing required fields in DeleteObject" if version.nil? || kind.nil? || key.nil?

            new(version: version, kind: kind, key: key.to_sym)
          end
        end

        #
        # PutObject specifies the addition of a particular object with upsert semantics.
        #
        class PutObject
          # @return [Integer] The version
          attr_reader :version

          # @return [String] The object kind ({LaunchDarkly::Interfaces::DataSystem::ObjectKind})
          attr_reader :kind

          # @return [Symbol] The key
          attr_reader :key

          # @return [Hash] The object data
          attr_reader :object

          #
          # @param version [Integer] The version
          # @param kind [String] The object kind ({LaunchDarkly::Interfaces::DataSystem::ObjectKind})
          # @param key [Symbol] The key
          # @param object [Hash] The object data
          #
          def initialize(version:, kind:, key:, object:)
            @version = version
            @kind = kind
            @key = key
            @object = object
          end

          #
          # Returns the event name.
          #
          # @return [Symbol]
          #
          def name
            LaunchDarkly::Interfaces::DataSystem::EventName::PUT_OBJECT
          end

          #
          # Serializes the PutObject to a JSON-compatible hash.
          #
          # @return [Hash]
          #
          def to_h
            {
              version: @version,
              kind: @kind,
              key: @key,
              object: @object,
            }
          end

          #
          # Deserializes a PutObject from a JSON-compatible hash.
          #
          # @param data [Hash] The hash representation
          # @return [PutObject]
          # @raise [ArgumentError] if required fields are missing
          #
          def self.from_h(data)
            version = data[:version]
            kind = data[:kind]
            key = data[:key]
            object_data = data[:object]

            raise ArgumentError, "Missing required fields in PutObject" if version.nil? || kind.nil? || key.nil? || object_data.nil?

            new(version: version, kind: kind, key: key.to_sym, object: object_data)
          end
        end

        #
        # Goodbye represents a goodbye event.
        #
        class Goodbye
          # @return [String] The reason for goodbye
          attr_reader :reason

          # @return [Boolean] True if the goodbye carries the FDv1 Fallback Directive in its protocolFallbackTTL field
          attr_reader :fallback_to_fdv1

          # @return [Numeric, nil] The directive's Fallback TTL in seconds, or nil if the field is not a number
          attr_reader :fallback_ttl

          #
          # @param reason [String] The reason for goodbye
          # @param fallback_to_fdv1 [Boolean] Whether the goodbye carries the FDv1 Fallback Directive
          # @param fallback_ttl [Numeric, nil] The directive's Fallback TTL in seconds
          #
          def initialize(reason:, fallback_to_fdv1: false, fallback_ttl: nil)
            @reason = reason
            @fallback_to_fdv1 = fallback_to_fdv1
            @fallback_ttl = fallback_ttl
          end

          #
          # Serializes the Goodbye to a JSON-compatible hash.
          #
          # @return [Hash]
          #
          def to_h
            {
              reason: @reason,
            }
          end

          #
          # Deserializes a Goodbye event from a JSON-compatible hash.
          #
          # @param data [Hash] The hash representation
          # @return [Goodbye]
          # @raise [ArgumentError] if required fields are missing
          #
          def self.from_h(data)
            reason = data[:reason]

            raise ArgumentError, "Missing required fields in Goodbye" if reason.nil?

            ttl = data[:protocolFallbackTTL]
            fallback_to_fdv1 = !ttl.nil?
            fallback_ttl = ttl.is_a?(Numeric) ? ttl : nil

            new(reason: reason, fallback_to_fdv1: fallback_to_fdv1, fallback_ttl: fallback_ttl)
          end
        end

        #
        # Error represents an error event.
        #
        class Error
          # @return [String] The payload ID
          attr_reader :payload_id

          # @return [String] The reason for the error
          attr_reader :reason

          #
          # @param payload_id [String] The payload ID
          # @param reason [String] The reason for the error
          #
          def initialize(payload_id:, reason:)
            @payload_id = payload_id
            @reason = reason
          end

          #
          # Serializes the Error to a JSON-compatible hash.
          #
          # @return [Hash]
          #
          def to_h
            {
              payloadId: @payload_id,
              reason: @reason,
            }
          end

          #
          # Deserializes an Error from a JSON-compatible hash.
          #
          # @param data [Hash] The hash representation
          # @return [Error]
          # @raise [ArgumentError] if required fields are missing
          #
          def self.from_h(data)
            payload_id = data[:payloadId]
            reason = data[:reason]

            raise ArgumentError, "Missing required fields in Error" if payload_id.nil? || reason.nil?

            new(payload_id: payload_id, reason: reason)
          end
        end
      end
    end
  end
end
