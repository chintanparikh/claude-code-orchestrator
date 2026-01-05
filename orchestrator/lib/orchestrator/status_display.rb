# frozen_string_literal: true

module Orchestrator
  # Real-time status display for all features
  class StatusDisplay
    LAYER_NAMES = %w[DB GQL-Q GQL-M REACT INTEG QA].freeze
    STATUS_SYMBOLS = {
      pending: "·",
      running: "▶",
      completed: "✓",
      failed: "✗"
    }.freeze

    attr_reader :features, :completed, :running, :failed, :logger

    def initialize(features:)
      @features = features
      @completed = Set.new
      @running = Set.new
      @failed = Set.new
      @logger = Orchestrator.logger
      @last_display_time = Time.now
      @file_log = []
      @mutex = Mutex.new
    end

    def update(completed:, running:, failed:)
      @mutex.synchronize do
        @completed = completed
        @running = running
        @failed = failed
      end
    end

    def log_file(action, path)
      @mutex.synchronize do
        short_path = path.sub(%r{.*/workspace/[^/]+/}, "")
        @file_log << { action: action, path: short_path, time: Time.now }
        # Keep last 20 file operations
        @file_log = @file_log.last(20)
      end
      # Print immediately
      puts "    #{action == :created ? "📄" : "✏️"} #{action.to_s.upcase}: #{short_path}"
    end

    # Display full status table
    def display
      puts "\n"
      puts "┌#{"─" * 78}┐"
      puts "│ #{"FEATURE STATUS".center(76)} │"
      puts "├#{"─" * 40}┬#{"─" * 37}┤"
      puts "│ #{"Feature".ljust(38)} │ #{LAYER_NAMES.map { |n| n.center(5) }.join(" ")} │"
      puts "├#{"─" * 40}┼#{"─" * 37}┤"

      features.each do |feature|
        name = feature["name"].slice(0, 36).ljust(38)
        layers = (0..5).map { |l| status_for(feature["id"], l).center(5) }.join(" ")
        puts "│ #{name} │ #{layers} │"
      end

      puts "└#{"─" * 40}┴#{"─" * 37}┘"

      # Summary
      total = features.count * 6
      done = @completed.count
      fails = @failed.count
      active = @running.count

      puts "\n📊 Progress: #{done}/#{total} (#{(done.to_f / total * 100).round(1)}%) | " \
           "Running: #{active} | Failed: #{fails}"

      # Recent files
      if @file_log.any?
        puts "\n📁 Recent file operations:"
        @file_log.last(5).each do |entry|
          icon = entry[:action] == :created ? "📄" : "✏️"
          puts "   #{icon} #{entry[:path]}"
        end
      end

      puts "\n"
    end

    # Compact single-line status update
    def display_compact
      total = features.count * 6
      done = @completed.count
      fails = @failed.count
      active = @running.count

      # Build feature status string
      status_str = features.map do |f|
        layers_done = (0..5).count { |l| @completed.include?("#{f["id"]}:#{l}") }
        layers_failed = (0..5).any? { |l| @failed.include?("#{f["id"]}:#{l}") }

        if layers_failed
          "✗"
        elsif layers_done == 6
          "✓"
        elsif layers_done > 0
          layers_done.to_s
        else
          "·"
        end
      end.join("")

      puts "[#{Time.now.strftime("%H:%M:%S")}] [#{status_str}] " \
           "#{done}/#{total} (#{(done.to_f / total * 100).round(1)}%) | " \
           "Active: #{active} | Failed: #{fails}"
    end

    # Should we display full status? (every 30 seconds)
    def should_display_full?
      Time.now - @last_display_time > 30
    end

    def mark_displayed
      @last_display_time = Time.now
    end

    private

    def status_for(feature_id, layer)
      node = "#{feature_id}:#{layer}"

      if @completed.include?(node)
        STATUS_SYMBOLS[:completed]
      elsif @failed.include?(node)
        STATUS_SYMBOLS[:failed]
      elsif @running.include?(node)
        STATUS_SYMBOLS[:running]
      else
        STATUS_SYMBOLS[:pending]
      end
    end
  end
end
