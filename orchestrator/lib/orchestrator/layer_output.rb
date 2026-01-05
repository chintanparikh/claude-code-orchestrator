# frozen_string_literal: true

module Orchestrator
  # Captures the output of a layer execution for progressive context building
  # This data is passed to dependent layers to give them context about what was created
  class LayerOutput
    attr_accessor :feature_id, :layer_index, :layer_type, :status,
                  :confidence, :files_modified, :summary,
                  :key_decisions, :concerns, :exports, :errors,
                  :validation_errors, :validation_warnings,
                  :executed_at

    def initialize(attrs = {})
      @feature_id = attrs[:feature_id]
      @layer_index = attrs[:layer_index]
      @layer_type = attrs[:layer_type]
      @status = attrs[:status] || :pending
      @confidence = attrs[:confidence] || 1.0
      @files_modified = attrs[:files_modified] || []
      @summary = attrs[:summary]
      @key_decisions = attrs[:key_decisions] || []
      @concerns = attrs[:concerns] || []
      @exports = attrs[:exports] || []
      @errors = attrs[:errors]
      @validation_errors = attrs[:validation_errors] || []
      @validation_warnings = attrs[:validation_warnings] || []
      @executed_at = attrs[:executed_at]
    end

    def success?
      @status.to_sym == :success
    end

    def failed?
      @status.to_sym == :failed
    end

    def low_confidence?
      @confidence < 0.7
    end

    def has_concerns?
      @concerns.any? || @validation_warnings.any?
    end

    # Convert to hash for JSON serialization
    def to_h
      {
        feature_id: @feature_id,
        layer_index: @layer_index,
        layer_type: @layer_type,
        status: @status,
        confidence: @confidence,
        files_modified: @files_modified,
        summary: @summary,
        key_decisions: @key_decisions,
        concerns: @concerns,
        exports: @exports,
        errors: @errors,
        validation_errors: @validation_errors,
        validation_warnings: @validation_warnings,
        executed_at: @executed_at&.iso8601
      }
    end

    # Create from hash (deserialization)
    def self.from_h(hash)
      new(
        feature_id: hash[:feature_id] || hash["feature_id"],
        layer_index: hash[:layer_index] || hash["layer_index"],
        layer_type: hash[:layer_type] || hash["layer_type"],
        status: (hash[:status] || hash["status"])&.to_sym,
        confidence: hash[:confidence] || hash["confidence"],
        files_modified: hash[:files_modified] || hash["files_modified"],
        summary: hash[:summary] || hash["summary"],
        key_decisions: hash[:key_decisions] || hash["key_decisions"],
        concerns: hash[:concerns] || hash["concerns"],
        exports: hash[:exports] || hash["exports"],
        errors: hash[:errors] || hash["errors"],
        validation_errors: hash[:validation_errors] || hash["validation_errors"],
        validation_warnings: hash[:validation_warnings] || hash["validation_warnings"],
        executed_at: parse_time(hash[:executed_at] || hash["executed_at"])
      )
    end

    # Format for inclusion in prompts to dependent layers
    def to_context_string
      parts = []

      parts << "### Layer #{@layer_index}: #{@layer_type}"
      parts << "**Status**: #{@status.to_s.upcase} (confidence: #{(@confidence * 100).round}%)"
      parts << "**Summary**: #{@summary}" if @summary

      if @files_modified.any?
        parts << "**Files Created/Modified**:"
        @files_modified.each { |f| parts << "  - #{f}" }
      end

      if @exports.any?
        parts << "**Exports (use these in your implementation)**:"
        @exports.each { |e| parts << "  - #{e}" }
      end

      if @key_decisions.any?
        parts << "**Key Decisions**:"
        @key_decisions.each { |d| parts << "  - #{d}" }
      end

      if @concerns.any?
        parts << "**Concerns to Address**:"
        @concerns.each { |c| parts << "  - #{c}" }
      end

      parts.join("\n")
    end

    # Parse a LAYER_RESULT block from Claude's response
    def self.parse_from_response(response, feature_id:, layer_index:, layer_type:)
      output = new(
        feature_id: feature_id,
        layer_index: layer_index,
        layer_type: layer_type,
        executed_at: Time.now
      )

      # Extract the LAYER_RESULT block
      if response =~ /LAYER_RESULT:(.*?)(?:```|$)/m
        result_block = ::Regexp.last_match(1)

        # Parse status
        if result_block =~ /status:\s*(\w+)/i
          output.status = ::Regexp.last_match(1).downcase.to_sym
        end

        # Parse confidence
        if result_block =~ /confidence:\s*([\d.]+)/i
          output.confidence = ::Regexp.last_match(1).to_f
        end

        # Parse files_modified (list)
        if result_block =~ /files_modified:\s*\n((?:\s*-\s*.+\n?)+)/i
          files_section = ::Regexp.last_match(1)
          output.files_modified = files_section.scan(/-\s*(.+)/).flatten.map(&:strip)
        end

        # Parse summary
        if result_block =~ /summary:\s*(.+?)(?=\n\w+:|$)/im
          output.summary = ::Regexp.last_match(1).strip
        end

        # Parse key_decisions (list)
        if result_block =~ /key_decisions:\s*\n((?:\s*-\s*.+\n?)+)/i
          decisions_section = ::Regexp.last_match(1)
          output.key_decisions = decisions_section.scan(/-\s*(.+)/).flatten.map(&:strip)
        end

        # Parse concerns (list)
        if result_block =~ /concerns:\s*\n((?:\s*-\s*.+\n?)+)/i
          concerns_section = ::Regexp.last_match(1)
          output.concerns = concerns_section.scan(/-\s*(.+)/).flatten.map(&:strip)
        end

        # Parse exports (list)
        if result_block =~ /exports:\s*\n((?:\s*-\s*.+\n?)+)/i
          exports_section = ::Regexp.last_match(1)
          output.exports = exports_section.scan(/-\s*(.+)/).flatten.map(&:strip)
        end

        # Parse errors
        if result_block =~ /errors:\s*(.+?)(?=\n\w+:|$)/im
          output.errors = ::Regexp.last_match(1).strip
        end
      else
        # No LAYER_RESULT block found - try to infer status
        output.status = response.downcase.include?("error") ? :failed : :success
        output.confidence = 0.5  # Lower confidence when no structured output
        output.summary = "Layer completed (unstructured response)"
      end

      output
    end

    private

    def self.parse_time(time_str)
      return nil unless time_str

      Time.parse(time_str)
    rescue ArgumentError
      nil
    end
  end
end
