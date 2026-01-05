# frozen_string_literal: true

require 'json'
require 'fileutils'

module Orchestrator
  # Shared decisions log for knowledge handoff between agents.
  # Agents read from this before implementing and write to it after making significant choices.
  # This ensures consistency across parallel agents working on different features.
  class DecisionsLog
    Decision = Struct.new(:id, :layer_id, :pattern_type, :decision, :example, :file_path, :timestamp, keyword_init: true)

    attr_reader :config, :decisions_file

    def initialize(config: nil)
      @config = config || Orchestrator.config
      @decisions_file = File.join(@config.memory_dir, 'decisions.json')
      @mutex = Mutex.new
      ensure_file_exists
    end

    # Add a new decision to the log
    def add(layer_id:, pattern_type:, decision:, example: nil, file_path: nil)
      @mutex.synchronize do
        data = load_data

        new_decision = {
          id: "dec_#{Time.now.to_i}_#{rand(1000)}",
          layer_id: layer_id,
          pattern_type: pattern_type,
          decision: decision,
          example: example,
          file_path: file_path,
          timestamp: Time.now.iso8601
        }

        data['decisions'] << new_decision
        save_data(data)

        new_decision
      end
    end

    # Get all decisions
    def all
      load_data['decisions']
    end

    # Get decisions for a specific pattern type
    def for_pattern(pattern_type)
      all.select { |d| d['pattern_type'] == pattern_type.to_s }
    end

    # Get decisions made by a specific layer
    def by_layer(layer_id)
      all.select { |d| d['layer_id'] == layer_id }
    end

    # Get the most recent decision for a pattern type
    def latest_for_pattern(pattern_type)
      for_pattern(pattern_type).max_by { |d| d['timestamp'] }
    end

    # Get decisions relevant to a set of layer types (for prompts)
    def relevant_for_layer_types(layer_types)
      pattern_types = layer_types.flat_map do |lt|
        PatternExtractor::LAYER_TO_PATTERN_MAP[lt.to_s] || []
      end.uniq.map(&:to_s)

      all.select { |d| pattern_types.include?(d['pattern_type']) }
    end

    # Format decisions for inclusion in a prompt
    def format_for_prompt(layer_types = nil)
      decisions = if layer_types
                    relevant_for_layer_types(layer_types)
                  else
                    all
                  end

      return "" if decisions.empty?

      sections = []
      sections << "## Implementation Decisions (from previous layers)"
      sections << ""
      sections << "The following decisions have been made by other agents. Follow these patterns for consistency:"
      sections << ""

      # Group by pattern type
      grouped = decisions.group_by { |d| d['pattern_type'] }

      grouped.each do |pattern_type, pattern_decisions|
        # Use the most recent decision for each pattern
        latest = pattern_decisions.max_by { |d| d['timestamp'] }

        sections << "### #{pattern_type.to_s.gsub('_', ' ').capitalize}"
        sections << ""
        sections << "**Decision**: #{latest['decision']}"

        if latest['file_path']
          sections << "**Reference**: `#{latest['file_path']}`"
        end

        if latest['example']
          sections << ""
          sections << "**Example**:"
          sections << "```ruby"
          sections << latest['example'].to_s.strip
          sections << "```"
        end

        sections << ""
      end

      sections.join("\n")
    end

    # Clear all decisions (useful for reset)
    def clear!
      @mutex.synchronize do
        save_data({ 'decisions' => [], 'created_at' => Time.now.iso8601 })
      end
    end

    # Check if we have any decisions
    def empty?
      all.empty?
    end

    # Get summary statistics
    def summary
      decisions = all
      {
        total: decisions.length,
        by_pattern: decisions.group_by { |d| d['pattern_type'] }.transform_values(&:count),
        by_layer: decisions.group_by { |d| d['layer_id'] }.transform_values(&:count),
        latest_timestamp: decisions.map { |d| d['timestamp'] }.max
      }
    end

    private

    def ensure_file_exists
      return if File.exist?(@decisions_file)

      FileUtils.mkdir_p(File.dirname(@decisions_file))
      save_data({ 'decisions' => [], 'created_at' => Time.now.iso8601 })
    end

    def load_data
      JSON.parse(File.read(@decisions_file))
    rescue JSON::ParserError, Errno::ENOENT
      { 'decisions' => [], 'created_at' => Time.now.iso8601 }
    end

    def save_data(data)
      File.write(@decisions_file, JSON.pretty_generate(data))
    end
  end
end
