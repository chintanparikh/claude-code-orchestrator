# frozen_string_literal: true

module Orchestrator
  # Builder for incremental mode that handles both creates and edits
  class Builder
    attr_reader :workspace, :logger, :config, :claude

    def initialize(workspace: nil)
      @workspace = workspace || Orchestrator.config.workspace
      @logger = Orchestrator.logger
      @config = Orchestrator.config
      @claude = Claude.new(timeout: 300)
    end

    # Build a layer for a feature
    def build_layer(feature:, layer:, context:, guidelines: nil)
      result = build_layer_with_output(
        feature: feature,
        layer: layer,
        context: context,
        guidelines: guidelines,
        previous_layer_context: nil
      )
      result[:success]
    end

    # Build a layer and return structured output with layer metadata
    # @return [Hash] { success: Boolean, layer_output: LayerOutput }
    def build_layer_with_output(feature:, layer:, context:, guidelines: nil, previous_layer_context: nil)
      logger.info("Building: #{feature.name} / #{layer.name}")

      # Build the prompt based on operation type
      prompt = if layer.edit?
                 build_edit_prompt(feature, layer, context, guidelines, previous_layer_context)
               else
                 build_create_prompt(feature, layer, context, guidelines, previous_layer_context)
               end

      # Call Claude
      response = @claude.call(prompt)

      # Parse response into changesets
      changesets = parse_response_to_changesets(response, layer)

      # Execute changesets
      success = execute_changesets(changesets, feature)

      # Run any embedded commands
      run_embedded_commands(response) if success

      # Parse layer output from response
      layer_output = LayerOutput.parse_from_response(
        response,
        feature_id: feature.id,
        layer_index: feature.layers.layers.index(layer),
        layer_type: layer.type
      )

      # If parsing failed to get files, use changeset files
      if layer_output.files_modified.empty? && changesets.any?
        layer_output.files_modified = changesets.map(&:file_path)
      end

      # Override status if execution failed
      layer_output.status = :failed unless success

      {
        success: success,
        layer_output: layer_output
      }
    end

    private

    def build_create_prompt(feature, layer, context, guidelines, previous_layer_context = nil)
      guidelines_section = guidelines ? "\n\nGUIDELINES:\n#{guidelines}" : ""
      previous_context_section = previous_layer_context ? "\n\nPREVIOUS LAYERS IN THIS FEATURE:\n#{previous_layer_context}" : ""

      <<~PROMPT
        You are building a new feature incrementally. Create the necessary files.

        #{context}
        #{previous_context_section}
        #{guidelines_section}

        TASK: Implement the #{layer.name} layer for #{feature.name}

        #{layer.description}

        #{files_instruction(layer)}

        IMPORTANT:
        - Create clean, production-ready code
        - Follow existing patterns in the codebase
        - Include proper imports and dependencies
        - Use exports from previous layers where applicable

        Return files in this format:
        ```filepath:relative/path/to/file.ext
        // file content here
        ```

        #{layer_result_instructions}
      PROMPT
    end

    def build_edit_prompt(feature, layer, context, guidelines, previous_layer_context = nil)
      guidelines_section = guidelines ? "\n\nGUIDELINES:\n#{guidelines}" : ""
      previous_context_section = previous_layer_context ? "\n\nPREVIOUS LAYERS IN THIS FEATURE:\n#{previous_layer_context}" : ""

      # Load current content of files to edit
      files_context = build_files_context(layer.files)

      <<~PROMPT
        You are modifying existing code to add a new feature. Edit the following files.

        #{context}
        #{previous_context_section}

        CURRENT FILE CONTENTS:
        #{files_context}
        #{guidelines_section}

        TASK: Modify files for #{layer.name} layer of #{feature.name}

        #{layer.description}

        IMPORTANT:
        - Make MINIMAL changes - only what's needed for this feature
        - Preserve existing functionality
        - Follow existing patterns and conventions
        - Do NOT rewrite entire files - make surgical edits
        - Use exports from previous layers where applicable

        Return the COMPLETE updated files (not diffs) in this format:
        ```filepath:relative/path/to/file.ext
        // complete updated file content here
        ```

        Only include files that need changes.

        #{layer_result_instructions}
      PROMPT
    end

    def layer_result_instructions
      <<~INSTRUCTIONS
        AFTER CREATING/EDITING FILES, provide a summary in this exact format:

        ```
        LAYER_RESULT:
        status: SUCCESS
        confidence: 0.85
        files_modified:
          - path/to/file1.rb
          - path/to/file2.tsx
        summary: Brief description of what was implemented
        key_decisions:
          - Why you chose this approach
        concerns:
          - Any uncertainty or issues for next layers to be aware of
        exports:
          - Name and purpose of key classes/functions/types created
        ```

        Confidence guidelines:
        - 0.9-1.0: Completely confident, clear requirements
        - 0.7-0.8: Mostly confident, minor assumptions made
        - 0.5-0.6: Moderately confident, significant assumptions
        - 0.3-0.4: Low confidence, unclear requirements
      INSTRUCTIONS
    end

    def files_instruction(layer)
      return "" if layer.files.empty?

      files_list = layer.files.map { |f| "- #{f}" }.join("\n")
      "FILES TO CREATE:\n#{files_list}"
    end

    def build_files_context(file_paths)
      parts = []

      file_paths.each do |path|
        full_path = File.join(@workspace, path)
        if File.exist?(full_path)
          content = File.read(full_path)
          parts << "=== #{path} ===\n```\n#{content}\n```"
        else
          parts << "=== #{path} === (does not exist yet)"
        end
      end

      parts.join("\n\n")
    end

    def parse_response_to_changesets(response, layer)
      builder = Changeset::Builder.new(@workspace)

      # Extract file blocks from response
      response.scan(/```(?:filepath:|[\w]+\s+filename=)([^\n]+)\n(.*?)```/m) do |path, content|
        file_path = path.strip
        # Remove leading slash if present
        file_path = file_path.sub(%r{^/}, "")

        # Handle absolute paths
        if file_path.start_with?(@workspace)
          file_path = file_path.sub("#{@workspace}/", "")
        end

        # Determine operation based on layer type and file existence
        full_path = File.join(@workspace, file_path)
        if layer.edit? || File.exist?(full_path)
          builder.edit(file_path, content: content.strip, description: "Edit for #{layer.name}")
        else
          builder.create(file_path, content: content.strip, description: "Create for #{layer.name}")
        end
      end

      builder.changesets
    end

    def execute_changesets(changesets, feature)
      return true if changesets.empty?

      logger.detail("Executing #{changesets.count} changesets...")

      changesets.each do |changeset|
        logger.file("#{changeset.operation.to_s.capitalize}: #{changeset.file_path}")

        success = changeset.execute(@workspace)
        unless success
          logger.error("Failed to execute: #{changeset.file_path}")
          return false
        end

        # Add to feature's changeset list for tracking
        feature.add_changeset(changeset)
      end

      true
    end

    def run_embedded_commands(response)
      # Extract and run shell commands
      response.scan(/```(?:bash|sh)\n(.*?)```/m) do |cmd_block|
        cmd = cmd_block.first.strip
        next if cmd.empty?

        # Skip dangerous commands
        next if dangerous_command?(cmd)

        logger.cmd("Running: #{cmd.lines.first.strip}")

        Bundler.with_unbundled_env do
          output, status = Open3.capture2e(cmd, chdir: @workspace)
          if status.success?
            logger.detail("Command succeeded")
          else
            logger.warn("Command failed: #{output.lines.last&.strip}")
          end
        end
      end
    end

    def dangerous_command?(cmd)
      dangerous_patterns = [
        /\brm\s+-rf\s+\//,      # rm -rf /
        /\brm\s+.*\s+\/\s*$/,   # rm ... /
        />\s*\/dev\/sd/,         # write to disk device
        /mkfs/,                  # format filesystem
        /dd\s+.*of=\/dev/,       # dd to device
      ]

      dangerous_patterns.any? { |p| cmd.match?(p) }
    end
  end

  # Alias for backward compatibility
  IncrementalBuilder = Builder
end
