# frozen_string_literal: true

require "json"

module WsmClient
  module Crypto
    # Produces deterministic, compact JSON with recursively sorted keys so that
    # signer and verifier always compute identical canonical byte sequences.
    module CanonicalJson
      module_function

      def dump(obj)
        JSON.generate(normalize(obj))
      end

      def normalize(obj)
        case obj
        when Hash
          obj.each_with_object({}) { |(k, v), acc| acc[k.to_s] = normalize(v) }
             .sort_by { |k, _| k }
             .to_h
        when Array
          obj.map { |v| normalize(v) }
        else
          obj
        end
      end
    end
  end
end
