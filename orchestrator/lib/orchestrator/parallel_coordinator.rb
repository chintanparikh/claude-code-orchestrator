# frozen_string_literal: true

require 'json'

module Orchestrator
  # Parallel coordinator that outputs ready layers for Claude Code Task agents
  # Uses plan-first approach: agents explore codebase and plan before implementing
  # This is designed to be called by a Claude Code session that will spawn subagents
  class ParallelCoordinator
    attr_reader :workspace, :features_file, :guidelines_file, :logger, :state, :config, :decisions_log

    def initialize(workspace: nil, features_file: nil, guidelines_file: nil, config: nil)
      @config = config || Orchestrator.config
      @workspace = workspace || @config.workspace
      @features_file = features_file || File.join(@config.memory_dir, 'features.json')
      @guidelines_dir = File.join(@config.base_dir, 'guidelines')
      @guidelines_file = guidelines_file || File.join(@config.context_dir, 'guidelines.md')
      @specs_dir = File.join(@config.memory_dir, 'feature_specs')
      @state = State.new(config: @config)
      @logger = Orchestrator.logger
      @guidelines = load_all_guidelines
      @decisions_log = DecisionsLog.new(config: @config)
      @pattern_extractor = PatternExtractor.new(config: @config)
    end

    def load_all_guidelines
      guidelines_content = []

      # Load from guidelines/ directory if it exists
      if File.directory?(@guidelines_dir)
        Dir.glob(File.join(@guidelines_dir, '*.md')).each do |file|
          content = File.read(file)
          guidelines_content << "# From #{File.basename(file)}\n\n#{content}"
        end
      end

      # Also load from context/guidelines.md if it exists
      if File.exist?(@guidelines_file)
        content = File.read(@guidelines_file)
        guidelines_content << "# From guidelines.md\n\n#{content}"
      end

      guidelines_content.join("\n\n---\n\n")
    end

    # Output ready layers as JSON for Claude Code to spawn as Task agents
    # Returns: :complete, :ready, :deadlock, or :error
    def run
      logger.banner("PARALLEL BUILD COORDINATOR")

      validate_inputs!

      @features_data = JSON.parse(File.read(@features_file))

      total_layers = @features_data['features'].sum { |f| f['layers'].length }
      completed_count = @state.completed_layers.values.sum(&:length)

      # Update status to in_progress if we have work to do
      if completed_count < total_layers
        @state.status = 'in_progress'
        @state.save!
      end

      logger.info("Features: #{@features_data['features'].length}")
      logger.info("Total layers: #{total_layers}, Completed: #{completed_count}, Remaining: #{total_layers - completed_count}")

      if completed_count >= total_layers
        logger.ok("All layers already completed!")
        @state.status = 'completed'
        @state.save!
        output_result({ status: 'complete', ready_layers: [] })
        return :complete
      end

      ready_layers = find_ready_layers

      if ready_layers.empty?
        remaining = count_remaining_layers
        if remaining == 0
          logger.ok("All layers complete!")
          output_result({ status: 'complete', ready_layers: [] })
          return :complete
        else
          logger.error("No ready layers but #{remaining} remaining - possible deadlock")
          output_result({ status: 'deadlock', remaining: remaining, ready_layers: [] })
          return :deadlock
        end
      end

      logger.info("")
      logger.info("Ready to build #{ready_layers.length} layers in parallel:")
      ready_layers.each { |l| logger.detail("  - #{l[:feature_id]}:#{l[:layer_idx]} - #{l[:layer]['description'][0..60]}...") }

      # Build prompts for each ready layer
      layers_with_prompts = ready_layers.map do |layer_info|
        {
          feature_id: layer_info[:feature_id],
          feature_name: layer_info[:feature_name],
          layer_idx: layer_info[:layer_idx],
          layer_type: layer_info[:layer]['type'],
          description: layer_info[:layer]['description'],
          prompt: build_layer_prompt(layer_info)
        }
      end

      output_result({
        status: 'ready',
        total_layers: total_layers,
        completed: completed_count,
        remaining: total_layers - completed_count,
        ready_layers: layers_with_prompts
      })

      :ready
    end

    # Mark a layer as completed (called after Task agent finishes)
    # Optionally accepts decision notes to record in the decisions log
    def mark_complete(feature_id, layer_idx, decisions: nil)
      @features_data ||= JSON.parse(File.read(@features_file))

      @state.mark_layer_completed(feature_id, layer_idx)

      # Record any decisions made by this layer
      if decisions.is_a?(Array)
        decisions.each do |decision|
          @decisions_log.add(
            layer_id: "#{feature_id}:#{layer_idx}",
            pattern_type: decision[:pattern_type] || decision['pattern_type'],
            decision: decision[:decision] || decision['decision'],
            example: decision[:example] || decision['example'],
            file_path: decision[:file_path] || decision['file_path']
          )
        end
        logger.detail("Recorded #{decisions.length} decision(s) from #{feature_id}:#{layer_idx}")
      elsif decisions.is_a?(Hash)
        @decisions_log.add(
          layer_id: "#{feature_id}:#{layer_idx}",
          pattern_type: decisions[:pattern_type] || decisions['pattern_type'],
          decision: decisions[:decision] || decisions['decision'],
          example: decisions[:example] || decisions['example'],
          file_path: decisions[:file_path] || decisions['file_path']
        )
        logger.detail("Recorded decision from #{feature_id}:#{layer_idx}")
      end

      # Check if feature is complete
      feature = @features_data['features'].find { |f| f['id'] == feature_id }
      if feature && (@state.completed_layers[feature_id] || []).length >= feature['layers'].length
        @state.mark_feature_completed(feature_id)
      end

      # Check if ALL layers across all features are complete
      total_layers = @features_data['features'].sum { |f| f['layers'].length }
      completed_count = @state.completed_layers.values.sum(&:length)

      if completed_count >= total_layers
        @state.status = 'completed'
        @state.save!
        logger.ok("All layers complete! Build finished.")
      end

      logger.ok("Marked #{feature_id}:#{layer_idx} as complete (#{completed_count}/#{total_layers} total)")
    end

    private

    def output_result(data)
      puts ""
      puts "PARALLEL_COORDINATOR_OUTPUT:"
      puts JSON.generate(data)

      instance_flag = @config.instance_id ? " --instance #{@config.instance_id}" : ""
      orchestrator_dir = File.expand_path("../..", __dir__)

      case data[:status]
      when 'ready'
        if data[:ready_layers]&.any?
          puts ""
          puts "CLAUDE_ACTION_REQUIRED: PARALLEL_BUILD"
          puts ""
          puts "=" * 60
          puts "SPAWN ALL #{data[:ready_layers].length} TASK AGENTS IN A SINGLE MESSAGE"
          puts "=" * 60
          puts ""
          puts "You MUST call the Task tool #{data[:ready_layers].length} times in ONE response."
          puts "Each task should use: run_in_background: true"
          puts ""
          puts "TASKS TO SPAWN:"
          data[:ready_layers].each_with_index do |layer, i|
            puts ""
            puts "  [#{i + 1}] #{layer[:feature_id]}:#{layer[:layer_idx]}"
            puts "      description: 'Build #{layer[:feature_name]} layer #{layer[:layer_idx]}'"
            puts "      subagent_type: 'general-purpose'"
            puts "      run_in_background: true"
          end
          puts ""
          puts "AFTER ALL AGENTS COMPLETE:"
          puts ""
          puts "1. Use TaskOutput to wait for each agent to finish"
          puts "2. Mark each layer complete with:"
          data[:ready_layers].each do |layer|
            puts "   cd #{orchestrator_dir} && bundle exec bin/orchestrate mark_complete #{layer[:feature_id]} #{layer[:layer_idx]}#{instance_flag}"
          end
          puts ""
          puts "3. Get next batch:"
          puts "   cd #{orchestrator_dir} && bundle exec bin/orchestrate build#{instance_flag}"
          puts ""
          puts "NOTE: The 'prompt' field for each layer is in the JSON above (PARALLEL_COORDINATOR_OUTPUT)."
          puts "Use ready_layers[i].prompt as the prompt for Task #{data[:ready_layers].length > 1 ? 'i+1' : '1'}."
        end

      when 'complete'
        puts ""
        puts "CLAUDE_ACTION_REQUIRED:"
        puts "All layers complete! The build is finished."
        puts ""
        puts "NEXT STEP: Run the finalize command to commit changes and prepare the branch:"
        puts "  cd #{orchestrator_dir} && bundle exec bin/orchestrate finalize #{@config.instance_id}"
        puts ""
        puts "The finalize command will:"
        puts "  1. Commit all changes in the workspace"
        puts "  2. Remove the worktree"
        puts "  3. Check out the branch in the main repo with changes unstaged for review"

      when 'deadlock'
        puts ""
        puts "CLAUDE_ACTION_REQUIRED:"
        puts "ERROR: Build is stuck - #{data[:remaining]} layers remaining but none are ready."
        puts "This may indicate a dependency cycle or missing prerequisites."
        puts "Check the state file and features.json for issues."
      end
    end

    def validate_inputs!
      raise "Features file not found: #{@features_file}" unless File.exist?(@features_file)
      raise "Workspace not found: #{@workspace}" unless Dir.exist?(@workspace)
    end

    def find_ready_layers
      ready = []
      completed = @state.completed_layers

      @features_data['features'].each do |feature|
        feature_id = feature['id']
        depends_on = feature['depends_on'] || []
        feature_completed = completed[feature_id] || []

        # Check if all dependent features are complete
        deps_satisfied = depends_on.all? do |dep_id|
          dep_feature = @features_data['features'].find { |f| f['id'] == dep_id }
          next true unless dep_feature

          dep_layers = completed[dep_id] || []
          dep_layers.length >= dep_feature['layers'].length
        end

        next unless deps_satisfied

        # Find ALL incomplete layers that can run in parallel
        # Two layers can run in parallel if:
        # 1. They don't have sequential dependencies (previous layer must be done)
        # 2. OR their files don't overlap (they work on different files)
        layers_ready_for_feature = []
        layers_in_progress_files = Set.new  # Track files already being worked on

        feature['layers'].each_with_index do |layer, idx|
          next if feature_completed.include?(idx)

          layer_files = Set.new(layer['files'] || [])
          previous_done = idx == 0 || feature_completed.include?(idx - 1)

          # A layer is ready if:
          # 1. Previous layer is done (sequential dependency satisfied), OR
          # 2. This layer's files don't overlap with any layer we're already processing
          can_run = previous_done || (layer_files.any? && (layer_files & layers_in_progress_files).empty?)

          if can_run
            layers_ready_for_feature << {
              feature_id: feature_id,
              feature_name: feature['name'],
              feature_desc: feature['description'],
              layer_idx: idx,
              layer: layer,
              total_layers: feature['layers'].length
            }
            # Track these files as "in progress" for overlap checking
            layers_in_progress_files.merge(layer_files)
          end
        end

        ready.concat(layers_ready_for_feature)
      end

      ready
    end

    def count_remaining_layers
      total = @features_data['features'].sum { |f| f['layers'].length }
      done = @state.completed_layers.values.sum(&:length)
      total - done
    end

    def build_layer_prompt(layer_info)
      feature_id = layer_info[:feature_id]
      layer = layer_info[:layer]
      layer_type = layer['type']&.downcase || ''

      # Load feature spec if available
      spec_file = File.join(@specs_dir, "#{feature_id}.md")
      spec_content = File.exist?(spec_file) ? File.read(spec_file) : ""

      files_list = (layer['files'] || []).map { |f| "- #{f}" }.join("\n")

      # Get decisions context from previous layers
      decisions_context = @decisions_log.format_for_prompt([layer_type])

      # Get pattern examples for this layer type
      pattern_examples = build_pattern_examples_for_layer(layer_type)

      # Check if this is a QA/Testing layer
      is_qa_layer = layer_type.include?('qa') || layer_type.include?('test') ||
                    layer['description']&.downcase&.include?('test') ||
                    layer_info[:layer_idx] == layer_info[:total_layers] - 1

      if is_qa_layer
        build_qa_layer_prompt(layer_info, spec_content, files_list, decisions_context, pattern_examples)
      else
        build_implementation_layer_prompt(layer_info, spec_content, files_list, decisions_context, pattern_examples)
      end
    end

    def build_pattern_examples_for_layer(layer_type)
      examples = @pattern_extractor.get_examples_for_types([layer_type])
      return "" if examples.empty?

      sections = []
      sections << "## GOLDEN EXAMPLES (MUST FOLLOW THESE PATTERNS)"
      sections << ""
      sections << "The following code examples are from the codebase. Your implementation MUST follow these patterns exactly."
      sections << ""

      examples.each do |pt_str, data|
        source_label = data[:source] == 'reference' ? ' (from reference codebase)' : ''
        sections << "### #{pt_str.gsub('_', ' ').split.map(&:capitalize).join(' ')}#{source_label}"
        sections << ""
        sections << "**Description**: #{data[:description]}" if data[:description]
        sections << ""

        if data[:example]
          # Truncate very long examples
          example = data[:example].to_s
          example = example[0..2000] + "\n# ... truncated ..." if example.length > 2000

          sections << "```ruby"
          sections << example.strip
          sections << "```"
          sections << ""
        end
      end

      sections.join("\n")
    end

    def build_implementation_layer_prompt(layer_info, spec_content, files_list, decisions_context, pattern_examples)
      feature_id = layer_info[:feature_id]
      layer = layer_info[:layer]

      <<~PROMPT
        You are implementing a feature layer. Use a plan-first approach for high quality.

        ## WORKSPACE
        #{@workspace}

        ## FEATURE
        **ID**: #{feature_id}
        **Name**: #{layer_info[:feature_name]}
        **Description**: #{layer_info[:feature_desc]}

        ## LAYER #{layer_info[:layer_idx] + 1} of #{layer_info[:total_layers]}
        **Type**: #{layer['type']}
        **Operation**: #{layer['operation']}
        **Description**: #{layer['description']}

        ## FILES TO #{layer['operation'].upcase}
        #{files_list}

        #{pattern_examples}

        #{decisions_context}

        ## FEATURE SPEC (READ THIS FIRST!)
        This spec describes exactly what needs to be implemented. Read and understand it before doing anything else.

        #{spec_content[0..8000]}

        ## CODE GUIDELINES (MUST FOLLOW)
        #{@guidelines[0..6000]}

        ## APPROACH: Read Spec → Read Guidelines → Explore → Implement

        ### Step 1: Read the Feature Spec Above
        Understand what this feature needs to accomplish before writing any code.

        ### Step 2: Read the Code Guidelines and Golden Examples
        Follow the coding standards and patterns defined in the guidelines.
        If GOLDEN EXAMPLES are provided above, you MUST follow those patterns exactly.

        ### Step 3: Explore the Codebase
        1. Use Glob to find related files in the codebase
        2. Use Grep to search for similar patterns/implementations
        3. Use Read to examine existing code you'll be extending
        4. Identify the patterns and conventions used

        ### Step 4: Implement
        Based on the spec, guidelines, and your exploration:
        1. #{layer['operation'] == 'create' ? 'Create the new files' : 'Edit the existing files'} as specified
        2. Follow the existing code patterns you discovered
        3. Ensure code is complete - no TODOs or placeholders
        4. Match the project's style and conventions exactly

        ## IMPORTANT
        - READ THE FEATURE SPEC FIRST - it contains critical implementation details
        - FOLLOW THE CODE GUIDELINES - they define quality standards
        - FOLLOW GOLDEN EXAMPLES EXACTLY - they show the correct patterns from the codebase
        - If previous layers made decisions (shown above), follow them for consistency
        - Explore BEFORE implementing - understand the codebase
        - Match existing patterns exactly - consistency is critical
        - Complete code only - no placeholders, no TODOs
        - Verify imports/requires are correct

        ## Response Format
        When complete, provide:
        ```
        LAYER_RESULT:
        status: SUCCESS
        feature_id: #{feature_id}
        layer_index: #{layer_info[:layer_idx]}
        files_modified: [list files]
        summary: [brief description]
        decisions_made:
          - pattern_type: [e.g., mutation_auth]
            decision: [what you decided]
            example: [short code snippet if relevant]
            file_path: [file where pattern is implemented]
        ```

        Begin by reading the feature spec above, then explore the codebase, then implement.
      PROMPT
    end

    def build_qa_layer_prompt(layer_info, spec_content, files_list, decisions_context, pattern_examples)
      feature_id = layer_info[:feature_id]
      layer = layer_info[:layer]

      # Extract the Testing Plan section from the spec
      testing_plan = extract_testing_plan(spec_content)

      <<~PROMPT
        You are writing and running tests for a feature. This is the QA layer.

        ## WORKSPACE
        #{@workspace}

        ## FEATURE
        **ID**: #{feature_id}
        **Name**: #{layer_info[:feature_name]}
        **Description**: #{layer_info[:feature_desc]}

        ## LAYER #{layer_info[:layer_idx] + 1} of #{layer_info[:total_layers]} (QA & Testing)
        **Type**: #{layer['type']}
        **Description**: #{layer['description']}

        #{pattern_examples}

        #{decisions_context}

        ## TESTING PLAN FROM FEATURE SPEC (FOLLOW THIS!)
        #{testing_plan}

        ## FULL FEATURE SPEC (for context)
        #{spec_content[0..6000]}

        ## CODE GUIDELINES
        #{@guidelines[0..4000]}

        ## YOUR TASK: Write and Run Tests

        ### Step 1: Read the Testing Plan Above
        The testing plan specifies exactly what tests to write:
        - Backend Tests (RSpec) - model specs, service specs, GraphQL specs
        - Frontend Tests (Vitest) - component tests, hook tests
        - E2E Tests (Playwright) - user flow tests

        ### Step 2: Explore Existing Tests
        1. Use Glob to find existing test files (spec/, __tests__/, e2e/)
        2. Use Read to examine test patterns used in this codebase
        3. Understand the testing conventions and helpers available

        ### Step 3: Write the Tests
        Based on the testing plan:
        1. Create/modify test files as specified
        2. Follow existing test patterns exactly (see GOLDEN EXAMPLES above if provided)
        3. Cover happy paths, edge cases, and error scenarios
        4. Use existing test helpers and factories

        ### Step 4: Run the Tests
        After writing tests, run them to verify they pass:
        - Backend: `bundle exec rspec {spec_file}`
        - Frontend: `npm test -- {test_file}` or `pnpm test {test_file}`
        - E2E: `npx playwright test {test_file}`

        ### Step 5: Fix Any Failures
        If tests fail:
        1. Read the error output carefully
        2. Fix the test or the implementation
        3. Re-run until all tests pass

        ## IMPORTANT
        - FOLLOW THE TESTING PLAN - it specifies what tests to write
        - FOLLOW GOLDEN EXAMPLES - they show the correct test patterns from the codebase
        - Match existing test patterns in the codebase
        - Tests must actually pass - don't just write them, run them
        - Cover the scenarios listed in the testing plan

        ## Response Format
        When complete, provide:
        ```
        LAYER_RESULT:
        status: SUCCESS
        feature_id: #{feature_id}
        layer_index: #{layer_info[:layer_idx]}
        tests_written:
          - path/to/spec1.rb
          - path/to/test1.test.tsx
        tests_passed: true/false
        summary: [what was tested and results]
        ```

        Begin by reading the testing plan, then explore existing tests, then write and run tests.
      PROMPT
    end

    def extract_testing_plan(spec_content)
      # Try to extract the "Testing Plan" or "7. Testing Plan" section
      if spec_content =~ /###?\s*7?\.?\s*Testing Plan(.*?)(?=###?\s*\d|###?\s*[A-Z]|\z)/mi
        $1.strip
      elsif spec_content =~ /Testing Plan(.*?)(?=###?\s*|\z)/mi
        $1.strip[0..3000]
      else
        "No specific testing plan found in spec. Write tests based on the feature description and success criteria."
      end
    end
  end
end
