# frozen_string_literal: true

require "thor"

module Orchestrator
  class CLI < Thor
    def self.exit_on_failure?
      true
    end

    class_option :workspace, type: :string, aliases: "-w",
                             desc: "Path to workspace directory"
    class_option :context, type: :string, aliases: "-c",
                           desc: "Path to context directory"
    class_option :verbose, type: :boolean, aliases: "-v",
                           desc: "Enable verbose output"
    class_option :parallel, type: :numeric, aliases: "-p",
                            desc: "Max parallel features (default: 3)"
    class_option :mcp, type: :boolean, aliases: "-m",
                       desc: "Use Playwright MCP for browser-based QA (deprecated, use --qa-mode)"
    class_option :qa_mode, type: :string, enum: %w[explore mcp static],
                           desc: "QA mode: explore (Chromium browser), mcp (Playwright MCP), static (generated tests)"
    class_option :qa_url, type: :string,
                          desc: "Base URL for QA testing (default: http://localhost:3000)"

    desc "interview", "Interview about the project before starting"
    option :plan, type: :string, desc: "Path to plan/goal file"
    option :interactive, type: :boolean, desc: "Use interactive terminal mode"
    def interview
      setup_config
      mode = options[:interactive] ? :interactive : :file
      interviewer = Interviewer.new(plan_file: options[:plan], mode: mode)
      result = interviewer.run

      # In file mode, output the questions as JSON for Claude Code to process
      if mode == :file && result.is_a?(Hash)
        puts ""
        puts "INTERVIEW_OUTPUT_JSON:"
        puts JSON.generate(result)
      end
    end

    desc "interview_next", "Generate next round of interview questions"
    def interview_next
      setup_config
      interviewer = Interviewer.new(mode: :file)
      result = interviewer.generate_next_questions

      puts "INTERVIEW_OUTPUT_JSON:"
      puts JSON.generate(result)
    end

    desc "interview_answer", "Submit answers to interview questions"
    option :answers, type: :string, required: true, desc: "JSON array of answers"
    def interview_answer
      setup_config
      interviewer = Interviewer.new(mode: :file)

      answers = JSON.parse(options[:answers])
      interviewer.save_answers(answers)

      # Generate next questions
      result = interviewer.generate_next_questions
      puts "INTERVIEW_OUTPUT_JSON:"
      puts JSON.generate(result)
    end

    desc "interview_finalize", "Finalize interview and generate spec"
    def interview_finalize
      setup_config
      interviewer = Interviewer.new(mode: :file)
      spec = interviewer.finalize_interview

      puts "Spec generated successfully"
    end

    desc "run", "Run full orchestration (auto-creates new instance, or use --instance to resume)"
    option :instance, type: :string, desc: "Resume a specific instance (otherwise creates new)"
    option :skip_interview, type: :boolean, desc: "Skip the interview step"
    option :skip_specs, type: :boolean, desc: "Skip feature spec generation"
    option :guidelines, type: :string, desc: "Guidelines file for code generation"
    option :base_branch, type: :string, default: "main", desc: "Base branch for new instance worktree"
    def run_orchestration
      # Handle instance creation/resumption
      instance_manager = InstanceManager.new
      logger = Orchestrator.logger

      if options[:instance]
        # Resume existing instance
        instance_id = options[:instance]
        unless instance_manager.instance_exists?(instance_id)
          logger.error("Instance #{instance_id} not found")
          logger.info("Use 'orchestrator instances' to list available instances")
          exit(1)
        end
        logger.banner("RESUMING INSTANCE: #{instance_id}")
        instance_manager.update_status(instance_id, "running")
      else
        # Create new instance
        instance_id = instance_manager.create_instance(base_branch: options[:base_branch])
        logger.banner("NEW INSTANCE: #{instance_id}")
      end

      # Build instance-aware config
      config = Config.new(instance_id: instance_id)
      config.workspace = instance_manager.worktree_path_for(instance_id)

      # Apply any command-line overrides
      config.verbose = options[:verbose] if options[:verbose]
      if options[:qa_mode]
        config.qa_mode = options[:qa_mode]
      elsif options[:mcp]
        config.qa_mode = "mcp"
      end
      config.qa_base_url = options[:qa_url] if options[:qa_url]

      # Ensure directories exist
      config.ensure_directories

      logger.info("Workspace: #{config.workspace}")
      logger.info("Memory: #{config.memory_dir}")
      logger.info("Logs: #{config.logs_dir}")
      logger.info("")

      # Check if setup is already complete (features + specs exist)
      setup_complete = setup_already_complete?(config)

      if setup_complete
        logger.banner("SETUP ALREADY COMPLETE")
        logger.info("Features and specs exist - skipping directly to build phase")
        logger.info("")
      else
        # Phase 1: Run setup (analyze, interview, decompose, generate specs)
        logger.banner("PHASE 1: SETUP")
        runner = UnifiedRunner.new(
          workspace: config.workspace,
          config: config,
          skip_interview: options[:skip_interview],
          skip_specs: options[:skip_specs]
        )

        unless runner.setup_only
          instance_manager.update_status(instance_id, "setup_incomplete")
          logger.error("Setup phase failed or paused (e.g., waiting for interview answers)")
          logger.info("")
          logger.info("To resume this instance:")
          logger.info("  bundle exec orchestrator run --instance #{instance_id}")
          exit(2)
        end
      end

      # Phase 2: Output ready layers for parallel execution
      logger.banner("PHASE 2: PARALLEL BUILD")
      logger.info("Setup complete. Checking for ready layers...")
      logger.info("")

      require_relative 'parallel_coordinator'

      coordinator = ParallelCoordinator.new(
        workspace: config.workspace,
        config: config,
        guidelines_file: options[:guidelines]
      )

      result = coordinator.run

      case result
      when :complete
        instance_manager.update_status(instance_id, "completed")

        # Rename branch to semantic name based on goal
        goal = config.load_goal || ""
        semantic_suffix = WorktreeManager.semantic_name_from_goal(goal)
        instance_manager.worktree_manager.rename_branch(instance_id, semantic_suffix)

        exit(0)
      when :ready
        # Layers ready to build - Claude will spawn Task agents
        # Don't mark as completed, keep as "building"
        instance_manager.update_status(instance_id, "building")
        exit(0)
      when :deadlock
        instance_manager.update_status(instance_id, "deadlock")
        exit(1)
      else
        instance_manager.update_status(instance_id, "failed")
        exit(1)
      end
    end

    desc "analyze", "Analyze an existing codebase"
    option :json, type: :boolean, desc: "Output analysis as JSON"
    def analyze
      setup_config

      runner = UnifiedRunner.new(workspace: options[:workspace])
      analysis = runner.analyze_only

      # Output as JSON for programmatic use
      if options[:json]
        puts JSON.pretty_generate(analysis.to_h)
      end

      exit(0)
    end

    desc "resume", "Resume an interrupted orchestration (outputs ready layers for parallel build)"
    option :instance, type: :string, desc: "Instance ID to resume"
    option :guidelines, type: :string, desc: "Guidelines file for code generation"
    def resume
      logger = Orchestrator.logger

      if options[:instance]
        config = Config.new(instance_id: options[:instance])
        instance_manager = InstanceManager.new
        config.workspace = instance_manager.worktree_path_for(options[:instance])
      else
        setup_config
        config = Orchestrator.config
      end

      logger.banner("RESUMING ORCHESTRATION")
      if options[:instance]
        logger.info("Instance: #{options[:instance]}")
      end

      require_relative 'parallel_coordinator'

      coordinator = ParallelCoordinator.new(
        workspace: config.workspace,
        config: config,
        guidelines_file: options[:guidelines]
      )

      result = coordinator.run
      exit(result == :complete || result == :ready ? 0 : 1)
    end

    desc "qa", "Run only QA and validation"
    option :feature, type: :string, desc: "Run QA for a specific feature ID"
    def qa
      setup_config
      config = Orchestrator.config
      logger = Orchestrator.logger

      logger.banner("QA MODE: #{config.qa_mode.upcase}")
      logger.info("Base URL: #{config.qa_base_url}")

      if options[:feature]
        # Run QA for a specific feature
        run_single_feature_qa(options[:feature])
      else
        runner = UnifiedRunner.new(workspace: options[:workspace])
        success = runner.qa_only
        exit(success ? 0 : 1)
      end
    end

    desc "explore", "Interactively explore the app with Chromium and fix issues"
    option :url, type: :string, desc: "Starting URL path (default: /)"
    option :feature, type: :string, desc: "Feature ID to focus exploration on"
    def explore
      setup_config
      config = Orchestrator.config
      logger = Orchestrator.logger

      logger.banner("BROWSER EXPLORATION QA")
      logger.info("Base URL: #{config.qa_base_url}")

      # If a feature is specified, use feature-based exploration
      if options[:feature]
        run_single_feature_qa(options[:feature], mode: :explore)
      else
        # General app exploration
        run_general_exploration(options[:url] || "/")
      end
    end

    desc "validate", "Run only validation checks"
    def validate
      setup_config

      runner = UnifiedRunner.new(workspace: options[:workspace])
      success = runner.validate_only
      exit(success ? 0 : 1)
    end

    desc "clean", "Clean orchestration state, logs, and memory"
    option :all, type: :boolean, desc: "Also clean logs and memory"
    def clean
      setup_config
      config = Orchestrator.config
      logger = Orchestrator.logger

      logger.banner("CLEANING ORCHESTRATOR STATE")

      # Clean state
      runner = UnifiedRunner.new(workspace: options[:workspace])
      runner.clean

      # Clean logs directory
      logs_dir = config.logs_dir
      if File.directory?(logs_dir)
        FileUtils.rm_rf(Dir.glob(File.join(logs_dir, "*")))
        logger.ok("Cleared logs directory: #{logs_dir}")
      end

      # Clean memory directory
      memory_dir = File.join(config.base_dir, "memory")
      if File.directory?(memory_dir)
        FileUtils.rm_rf(Dir.glob(File.join(memory_dir, "*")))
        logger.ok("Cleared memory directory: #{memory_dir}")
      end

      # Clean orchestrator-specific logs
      orch_logs = File.join(Orchestrator.root, "logs")
      if File.directory?(orch_logs)
        FileUtils.rm_rf(Dir.glob(File.join(orch_logs, "*")))
        logger.ok("Cleared orchestrator logs: #{orch_logs}")
      end

      # Clean workspace context file
      if config.workspace
        context_file = File.join(config.workspace, ".orchestrator_context.json")
        if File.exist?(context_file)
          File.delete(context_file)
          logger.ok("Removed workspace context file")
        end
      end

      # Clean spec.md (check both legacy and instance-specific locations)
      [File.join(config.base_dir, "spec.md"), File.join(config.memory_dir, "spec.md")].each do |spec_file|
        if File.exist?(spec_file)
          File.delete(spec_file)
          logger.ok("Removed #{spec_file}")
        end
      end

      logger.ok("Clean complete!")
    end

    desc "status", "Show current orchestration status"
    option :instance, type: :string, desc: "Instance ID"
    def status
      if options[:instance]
        config = Config.new(instance_id: options[:instance])
        instance_manager = InstanceManager.new
        config.workspace = instance_manager.worktree_path_for(options[:instance])
      else
        setup_config
        config = Orchestrator.config
      end

      state = State.new(config: config)
      logger = Orchestrator.logger

      logger.banner("ORCHESTRATION STATUS")
      if options[:instance]
        logger.info("Instance: #{options[:instance]}")
      end

      if state.in_progress?
        logger.info("Status: In Progress")
        logger.info("Current Layer: #{state.current_layer}")
        logger.info("Features: #{state.features.count}")
        logger.info("Completed Layers: #{state.completed_layers.values.flatten.uniq.count}")
        logger.info("Failed Features: #{state.failed_features.count}")
      else
        logger.info("Status: Not Running")
      end

      # Check for features file
      if File.exist?(config.features_file)
        features = JSON.parse(File.read(config.features_file))
        logger.info("")
        logger.info("Features Decomposition:")
        features["features"]&.each do |f|
          logger.detail("  • #{f["name"]} (#{f["id"]})")
        end
      end
    end

    desc "version", "Show version"
    def version
      puts "Orchestrator v#{Orchestrator::VERSION}"
    end

    # ==================== Instance Management Commands ====================

    desc "instances", "List all orchestrator instances"
    def instances
      instance_manager = InstanceManager.new
      logger = Orchestrator.logger
      pastel = Orchestrator.pastel

      logger.banner("ORCHESTRATOR INSTANCES")

      instances_list = instance_manager.list_instances

      if instances_list.empty?
        logger.info("No instances found.")
        logger.info("")
        logger.info("Run 'orchestrator run' to create a new instance.")
        return
      end

      instances_list.each do |inst|
        status_color = case inst[:status]
                       when "completed" then :green
                       when "running", "building" then :cyan
                       when "failed", "deadlock" then :red
                       when "merged" then :magenta
                       when "setup_incomplete" then :yellow
                       else :yellow
                       end

        status_str = pastel.send(status_color, inst[:status] || "unknown")
        logger.info("#{inst[:id]}: #{status_str}")
        logger.detail("  Branch: #{inst[:branch]}")
        logger.detail("  Worktree: #{inst[:worktree_path]}")
        logger.detail("  Created: #{inst[:created_at]}")
        if inst[:updated_at] != inst[:created_at]
          logger.detail("  Updated: #{inst[:updated_at]}")
        end
        logger.info("")
      end

      summary = instance_manager.summary
      logger.info("Total: #{summary[:total]} instances")
      summary[:by_status].each do |status, count|
        logger.detail("  #{status}: #{count}")
      end
    end

    desc "merge INSTANCE_ID", "Merge instance branch to main (optional, for when you want to combine work)"
    option :target, type: :string, default: "main", desc: "Target branch to merge into"
    option :squash, type: :boolean, default: false, desc: "Squash commits when merging"
    def merge(instance_id)
      instance_manager = InstanceManager.new
      logger = Orchestrator.logger

      unless instance_manager.instance_exists?(instance_id)
        logger.error("Instance #{instance_id} not found")
        exit(1)
      end

      logger.banner("MERGING INSTANCE: #{instance_id}")

      begin
        instance_manager.merge_instance(
          instance_id,
          target_branch: options[:target],
          squash: options[:squash]
        )
        logger.ok("Successfully merged #{instance_id} to #{options[:target]}")
      rescue Orchestrator::Error => e
        logger.error("Merge failed: #{e.message}")
        logger.info("")
        logger.info("You may need to resolve conflicts manually:")
        logger.info("  cd #{instance_manager.worktree_path_for(instance_id)}")
        logger.info("  git status")
        exit(1)
      end
    end

    desc "finalize INSTANCE_ID", "Finalize instance: commit changes, remove worktree, checkout branch in main repo with changes unstaged"
    option :message, type: :string, aliases: "-m", desc: "Commit message"
    def finalize(instance_id)
      instance_manager = InstanceManager.new
      logger = Orchestrator.logger

      unless instance_manager.instance_exists?(instance_id)
        logger.error("Instance #{instance_id} not found")
        exit(1)
      end

      logger.banner("FINALIZING INSTANCE: #{instance_id}")

      begin
        branch_name = instance_manager.finalize_instance(instance_id, commit_message: options[:message])
        logger.info("")
        logger.ok("Instance finalized successfully!")
        logger.info("")
        logger.info("You are now on branch: #{branch_name}")
        logger.info("All changes are unstaged - review with 'git status' and commit as desired.")
      rescue Orchestrator::Error => e
        logger.error("Finalize failed: #{e.message}")
        exit(1)
      end
    end

    desc "clean_instance INSTANCE_ID", "Remove an instance and its worktree"
    option :delete_branch, type: :boolean, default: false, desc: "Also delete the git branch"
    def clean_instance(instance_id)
      instance_manager = InstanceManager.new
      logger = Orchestrator.logger

      unless instance_manager.instance_exists?(instance_id)
        logger.error("Instance #{instance_id} not found")
        exit(1)
      end

      logger.banner("REMOVING INSTANCE: #{instance_id}")

      instance_manager.remove_instance(instance_id, delete_branch: options[:delete_branch])
      logger.ok("Instance #{instance_id} removed")

      if options[:delete_branch]
        logger.detail("  Branch also deleted")
      else
        logger.detail("  Branch preserved for history")
      end
    end

    desc "clean_all_instances", "Remove all instances and their worktrees"
    option :delete_branches, type: :boolean, default: false, desc: "Also delete git branches"
    option :force, type: :boolean, default: false, desc: "Skip confirmation"
    def clean_all_instances
      instance_manager = InstanceManager.new
      logger = Orchestrator.logger

      instances_list = instance_manager.list_instances

      if instances_list.empty?
        logger.info("No instances to clean.")
        return
      end

      logger.banner("CLEANING ALL INSTANCES")
      logger.warn("This will remove #{instances_list.count} instances:")
      instances_list.each { |i| logger.detail("  - #{i[:id]}") }
      logger.info("")

      unless options[:force]
        prompt = TTY::Prompt.new
        confirmed = prompt.yes?("Are you sure you want to remove all instances?")
        unless confirmed
          logger.info("Aborted.")
          return
        end
      end

      instances_list.each do |inst|
        begin
          instance_manager.remove_instance(inst[:id], delete_branch: options[:delete_branches])
          logger.ok("Removed: #{inst[:id]}")
        rescue Orchestrator::Error => e
          logger.error("Failed to remove #{inst[:id]}: #{e.message}")
        end
      end

      logger.ok("All instances cleaned!")
    end

    # ==================== End Instance Management Commands ====================

    desc "setup", "Run setup phases (analyze, interview, decompose, generate specs) without execution"
    option :instance, type: :string, desc: "Instance ID"
    option :skip_interview, type: :boolean, desc: "Skip the interview step"
    option :skip_specs, type: :boolean, desc: "Skip feature spec generation"
    option :parallel_specs, type: :boolean, desc: "Output spec prompts for parallel Task agent execution"
    def setup
      if options[:instance]
        config = Config.new(instance_id: options[:instance])
        instance_manager = InstanceManager.new
        config.workspace = instance_manager.worktree_path_for(options[:instance])
      else
        setup_config
        config = Orchestrator.config
      end

      runner = UnifiedRunner.new(
        workspace: config.workspace,
        config: config,
        skip_interview: options[:skip_interview],
        skip_specs: options[:skip_specs],
        parallel_specs: options[:parallel_specs]
      )

      success = runner.setup_only
      exit(success ? 0 : 1)
    end

    desc "build", "Execute the build phase (parallel layer execution via Task agents)"
    option :instance, type: :string, desc: "Instance ID"
    option :guidelines, type: :string, desc: "Guidelines file for code generation"
    def build
      if options[:instance]
        config = Config.new(instance_id: options[:instance])
        instance_manager = InstanceManager.new
        config.workspace = instance_manager.worktree_path_for(options[:instance])
      else
        setup_config
        config = Orchestrator.config
      end

      require_relative 'parallel_coordinator'

      coordinator = ParallelCoordinator.new(
        workspace: config.workspace,
        config: config,
        guidelines_file: options[:guidelines]
      )

      result = coordinator.run
      exit(result == :complete || result == :ready ? 0 : 1)
    end

    desc "debug", "Run debug phase (start server, open browser, fix issues iteratively)"
    option :instance, type: :string, desc: "Instance ID"
    option :reset, type: :boolean, desc: "Reset debug state and start fresh"
    def debug
      if options[:instance]
        config = Config.new(instance_id: options[:instance])
        instance_manager = InstanceManager.new
        config.workspace = instance_manager.worktree_path_for(options[:instance])
      else
        setup_config
        config = Orchestrator.config
      end

      logger = Orchestrator.logger

      debug_runner = DebugRunner.new(config: config, workspace: config.workspace)

      if options[:reset]
        debug_runner.reset!
        logger.ok("Debug state reset")
      end

      result = debug_runner.run

      case result
      when :complete
        logger.ok("Debug phase complete!")
        exit(0)
      when :skipped
        logger.info("Debug phase skipped (disabled in config)")
        exit(0)
      when :in_progress
        exit(0)  # Normal - waiting for Claude to take action
      when :failed
        logger.error("Debug phase failed!")
        exit(1)
      end
    end

    desc "mark_complete FEATURE_ID LAYER_IDX", "Mark a layer as completed"
    option :instance, type: :string, desc: "Instance ID"
    def mark_complete(feature_id, layer_idx)
      require_relative 'parallel_coordinator'

      if options[:instance]
        config = Config.new(instance_id: options[:instance])
        instance_manager = InstanceManager.new
        config.workspace = instance_manager.worktree_path_for(options[:instance])
      else
        setup_config
        config = Orchestrator.config
      end

      coordinator = ParallelCoordinator.new(workspace: config.workspace, config: config)
      coordinator.mark_complete(feature_id, layer_idx.to_i)
    end

    desc "coordinator", "Generate coordinator prompt for 8-agent parallel build"
    option :max_agents, type: :numeric, default: 8, desc: "Max parallel agents (default: 8)"
    option :output, type: :string, desc: "Output file path"
    def coordinator
      setup_config
      config = Orchestrator.config
      logger = Orchestrator.logger

      workspace = options[:workspace] || config.workspace
      max_agents = options[:max_agents]
      output_file = options[:output] || File.join(config.logs_dir, "coordinator_prompt.md")

      orchestrator_dir = File.expand_path("../..", __dir__)

      prompt = <<~PROMPT
        # Parallel Build Coordinator Session

        You are coordinating a parallel build with up to #{max_agents} concurrent Task agents.

        ## Configuration

        - **Workspace**: #{workspace}
        - **Max Parallel Agents**: #{max_agents}
        - **Orchestrator Dir**: #{orchestrator_dir}

        ## Commands

        ### Get Ready Layers
        ```bash
        cd #{orchestrator_dir} && bundle exec bin/orchestrate build -w #{workspace}
        ```

        ### Mark Layer Complete
        ```bash
        cd #{orchestrator_dir} && bundle exec bin/orchestrate mark_complete {FEATURE_ID} {LAYER_IDX} -w #{workspace}
        ```

        ## Your Process

        1. **Get ready layers**: Run the build command to get layers ready to build
        2. **Track active agents**: Maintain a map of task_id -> {feature_id, layer_idx}
        3. **Spawn up to #{max_agents} agents**: Use Task tool with run_in_background=true
        4. **Monitor completion**: Use TaskOutput with block=false to check status
        5. **Mark complete**: Run mark_complete for finished layers
        6. **Refill slots**: Immediately spawn new agents when slots open
        7. **Repeat**: Continue until all layers complete

        ## Key Rules

        1. **Spawn in ONE message**: Send multiple Task calls together to parallelize
        2. **Non-blocking checks**: Use TaskOutput(block=false) to avoid waiting
        3. **Immediate refill**: Spawn new agents as soon as slots open
        4. **Skip duplicates**: Don't spawn agents for layers already in progress
        5. **Use full prompts**: The orchestrator returns prompts - use them directly

        ## Task Spawning Pattern

        For each ready layer, spawn a Task like this:
        - description: "Build {feature_name} layer {idx}"
        - prompt: {prompt from ready_layers JSON}
        - subagent_type: "general-purpose"
        - run_in_background: true

        ## Monitoring Loop

        ```
        active_agents = {}

        WHILE not complete:
            # Check completed (non-blocking)
            FOR task_id in active_agents:
                IF TaskOutput(task_id, block=false).completed:
                    mark_complete(feature_id, layer_idx)
                    remove from active_agents

            # Get ready layers
            ready = run_build_command()

            IF ready.status == "complete":
                wait for remaining agents
                DONE

            # Fill slots
            open_slots = #{max_agents} - len(active_agents)
            spawn new agents for ready layers (up to open_slots)

            IF all #{max_agents} slots full:
                TaskOutput(any_task, block=true)  # Wait for one
        ```

        ## Start Now

        Run the build command to see ready layers, then spawn up to #{max_agents} agents.
      PROMPT

      FileUtils.mkdir_p(File.dirname(output_file))
      File.write(output_file, prompt)

      logger.banner("COORDINATOR PROMPT GENERATED")
      logger.info("Output: #{output_file}")
      logger.info("Max Agents: #{max_agents}")
      logger.info("")
      logger.info("To start parallel build, run Claude Code with:")
      logger.info("  claude -p \"Read #{output_file} and execute the coordinator instructions.\"")
    end

    desc "dashboard", "Start the web dashboard"
    option :port, type: :numeric, default: 4567, desc: "Port to run on (default: 4567)"
    option :host, type: :string, default: "127.0.0.1", desc: "Host to bind (default: 127.0.0.1)"
    def dashboard
      setup_config
      logger = Orchestrator.logger

      require "sinatra"
      require_relative "dashboard"

      # Set memory directory for API endpoints
      ENV["ORCHESTRATOR_MEMORY_DIR"] = Orchestrator.config.memory_dir

      logger.banner("ORCHESTRATOR DASHBOARD")
      logger.info("Starting web dashboard...")
      logger.info("URL: http://#{options[:host]}:#{options[:port]}")
      logger.info("")
      logger.info("Press Ctrl+C to stop")
      logger.info("")

      Dashboard.set :port, options[:port]
      Dashboard.set :bind, options[:host]
      Dashboard.run!
    end

    private

    def setup_config
      config = Orchestrator.config
      config.workspace = options[:workspace] if options[:workspace]
      config.context_dir = options[:context] if options[:context]
      config.verbose = options[:verbose] if options[:verbose]

      # QA settings
      if options[:qa_mode]
        config.qa_mode = options[:qa_mode]
      elsif options[:mcp]
        config.qa_mode = "mcp"  # Backwards compatibility
      end
      config.qa_base_url = options[:qa_url] if options[:qa_url]
    end

    # Check if setup phases are already complete for this instance
    def setup_already_complete?(config)
      # Must have features.json
      return false unless File.exist?(config.features_file)

      # Must have feature specs directory with at least one spec
      specs_dir = File.join(config.memory_dir, "feature_specs")
      return false unless File.directory?(specs_dir)

      # Load features and check that specs exist for all of them
      begin
        features_data = JSON.parse(File.read(config.features_file))
        feature_ids = features_data["features"]&.map { |f| f["id"] } || []
        return false if feature_ids.empty?

        # Check that at least one spec exists (we don't require all - some may have failed)
        spec_files = Dir.glob(File.join(specs_dir, "*.md"))
        return false if spec_files.empty?

        true
      rescue JSON::ParserError
        false
      end
    end

    def run_single_feature_qa(feature_id, mode: nil)
      config = Orchestrator.config
      logger = Orchestrator.logger

      # Load features
      unless File.exist?(config.features_file)
        logger.error("No features file found. Run decomposition first.")
        exit(1)
      end

      features_data = JSON.parse(File.read(config.features_file))
      feature = features_data["features"]&.find { |f| f["id"] == feature_id }

      unless feature
        logger.error("Feature '#{feature_id}' not found")
        exit(1)
      end

      logger.info("Running QA for feature: #{feature["name"]}")

      qa_mode = mode || config.qa_mode.to_sym
      qa = FeatureQA.new(feature: feature, mode: qa_mode)
      success = qa.run

      exit(success ? 0 : 1)
    end

    def run_general_exploration(start_url)
      config = Orchestrator.config
      logger = Orchestrator.logger

      # Create a synthetic feature for general exploration
      synthetic_feature = {
        "id" => "general_exploration",
        "name" => "General App Exploration",
        "description" => "Explore the entire application and find issues",
        "test_steps" => [
          { "action" => "navigate", "url" => start_url }
        ],
        "success_criteria" => [
          "No JavaScript console errors",
          "All pages load without errors",
          "UI elements are properly rendered",
          "Links and buttons work correctly"
        ]
      }

      explorer = BrowserExplorerQA.new(feature: synthetic_feature)
      success = explorer.run

      exit(success ? 0 : 1)
    end
  end
end
