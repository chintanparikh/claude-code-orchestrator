# frozen_string_literal: true

module Orchestrator
  # Represents a file operation (create, edit, delete)
  # Used to track what changes a feature will make
  class Changeset
    OPERATIONS = %i[create edit delete rename move].freeze

    attr_accessor :file_path, :operation, :description, :content,
                  :original_content, :diff, :status, :executed_at

    def initialize(file_path:, operation:, description: nil)
      raise ArgumentError, "Invalid operation: #{operation}" unless OPERATIONS.include?(operation.to_sym)

      @file_path = file_path
      @operation = operation.to_sym
      @description = description
      @content = nil           # New content (for create/edit)
      @original_content = nil  # Original content (for edit, captured before change)
      @diff = nil              # Computed diff (for edit)
      @status = :pending       # :pending, :executed, :failed, :reverted
      @executed_at = nil
    end

    def create?
      @operation == :create
    end

    def edit?
      @operation == :edit
    end

    def delete?
      @operation == :delete
    end

    def rename?
      @operation == :rename
    end

    def move?
      @operation == :move
    end

    # Capture original content before editing
    def capture_original(workspace)
      return unless edit?

      full_path = File.join(workspace, @file_path)
      @original_content = File.read(full_path) if File.exist?(full_path)
    end

    # Set the new content
    def set_content(content)
      @content = content
      compute_diff if edit? && @original_content
    end

    # Compute diff between original and new content
    def compute_diff
      return unless @original_content && @content

      require "diff/lcs"
      require "diff/lcs/hunk"

      old_lines = @original_content.lines
      new_lines = @content.lines
      diffs = Diff::LCS.diff(old_lines, new_lines)

      @diff = format_diff(diffs, old_lines, new_lines)
    rescue LoadError
      # diff-lcs not available, store simple marker
      @diff = "[Diff computation requires diff-lcs gem]"
    end

    # Execute the changeset
    def execute(workspace)
      full_path = File.join(workspace, @file_path)

      case @operation
      when :create
        FileUtils.mkdir_p(File.dirname(full_path))
        File.write(full_path, @content)
      when :edit
        capture_original(workspace) unless @original_content
        File.write(full_path, @content)
      when :delete
        @original_content = File.read(full_path) if File.exist?(full_path)
        File.delete(full_path) if File.exist?(full_path)
      end

      @status = :executed
      @executed_at = Time.now
      true
    rescue StandardError => e
      @status = :failed
      @error = e.message
      false
    end

    # Revert the changeset (undo)
    def revert(workspace)
      return false unless @status == :executed

      full_path = File.join(workspace, @file_path)

      case @operation
      when :create
        File.delete(full_path) if File.exist?(full_path)
      when :edit
        File.write(full_path, @original_content) if @original_content
      when :delete
        File.write(full_path, @original_content) if @original_content
      end

      @status = :reverted
      true
    rescue StandardError
      false
    end

    # Get a summary of the change
    def summary
      case @operation
      when :create
        "Create #{@file_path}"
      when :edit
        lines_changed = @diff&.lines&.count { |l| l.start_with?("+", "-") } || 0
        "Edit #{@file_path} (~#{lines_changed} lines)"
      when :delete
        "Delete #{@file_path}"
      when :rename, :move
        "#{@operation.capitalize} #{@file_path}"
      end
    end

    def to_h
      {
        file_path: @file_path,
        operation: @operation,
        description: @description,
        status: @status,
        executed_at: @executed_at&.iso8601,
        has_content: !@content.nil?,
        has_diff: !@diff.nil?
      }
    end

    def self.from_h(hash)
      changeset = new(
        file_path: hash[:file_path],
        operation: hash[:operation]&.to_sym || :create,
        description: hash[:description]
      )
      changeset.status = (hash[:status] || :pending).to_sym
      changeset.executed_at = Time.parse(hash[:executed_at]) if hash[:executed_at]
      changeset
    end

    # Builder for creating changesets from Claude's output
    class Builder
      def initialize(workspace)
        @workspace = workspace
        @changesets = []
      end

      def create(file_path, content:, description: nil)
        cs = Changeset.new(file_path: file_path, operation: :create, description: description)
        cs.set_content(content)
        @changesets << cs
        self
      end

      def edit(file_path, content:, description: nil)
        cs = Changeset.new(file_path: file_path, operation: :edit, description: description)
        cs.capture_original(@workspace)
        cs.set_content(content)
        @changesets << cs
        self
      end

      def delete(file_path, description: nil)
        cs = Changeset.new(file_path: file_path, operation: :delete, description: description)
        cs.capture_original(@workspace)
        @changesets << cs
        self
      end

      def changesets
        @changesets
      end

      # Parse Claude's response for file blocks and create changesets
      def parse_response(response, workspace)
        # Extract file blocks: ```filepath:/path/to/file or ```ruby filename=/path/to/file
        response.scan(/```(?:filepath:|[\w]+\s+filename=)([^\n]+)\n(.*?)```/m) do |path, content|
          file_path = path.strip.sub(%r{^/}, "")

          # Determine if create or edit
          full_path = File.join(workspace, file_path)
          if File.exist?(full_path)
            edit(file_path, content: content.strip, description: "Edit from Claude response")
          else
            create(file_path, content: content.strip, description: "Create from Claude response")
          end
        end

        self
      end
    end

    private

    def format_diff(diffs, old_lines, new_lines)
      return "" if diffs.empty?

      output = []
      output << "--- a/#{@file_path}"
      output << "+++ b/#{@file_path}"

      diffs.each do |diff|
        diff.each do |change|
          case change.action
          when "-"
            output << "-#{change.element}"
          when "+"
            output << "+#{change.element}"
          end
        end
      end

      output.join
    end
  end
end
