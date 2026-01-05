# frozen_string_literal: true

module Orchestrator
  class Config
    attr_accessor :workspace, :goal_file, :guidelines_file, :guidelines_dir, :context_dir, :reference_dir,
                  :memory_dir, :logs_dir, :comms_dir, :screenshots_dir,
                  :max_parallel, :max_fix_attempts, :claude_timeout, :claude_model,
                  :planning_model, :coding_model, :use_hybrid_coding,
                  :enable_code_review, :enable_frontend_skill,
                  :qa_mode, :qa_base_url,
                  :verbose, :base_dir, :instance_id,
                  # Adversarial agent settings
                  :enable_layer_critic, :layer_critic_retry_on_reject,
                  :enable_red_team, :red_team_block_on_critical,
                  :enable_architecture_skeptic, :architecture_skeptic_max_iterations,
                  :enable_spec_critic, :spec_critic_auto_improve,
                  :enable_feature_validation,
                  # Debug phase settings
                  :enable_debug_phase

    def initialize(base_dir: nil, instance_id: nil)
      # Orchestrator.root is /path/to/autonomous-claude/orchestrator
      # We want /path/to/autonomous-claude
      @base_dir = base_dir || File.expand_path("..", Orchestrator.root)
      @instance_id = instance_id

      # Shared directories (same for all instances)
      @goal_file = File.join(@base_dir, "goal.txt")
      @guidelines_dir = File.join(@base_dir, "guidelines")   # Guidelines directory
      @guidelines_file = File.join(@guidelines_dir, "code_quality.md")  # Legacy: single file
      @context_dir = File.join(@base_dir, "context")      # Documents, images, specs
      @reference_dir = File.join(@base_dir, "reference")  # Reference codebases
      @comms_dir = File.join(@base_dir, "comms")
      @screenshots_dir = File.join(@base_dir, "screenshots")

      # Instance-specific or default directories
      if @instance_id
        # Instance mode: isolated paths per instance
        # Workspace is set separately via InstanceManager (worktree path)
        @workspace = nil
        @memory_dir = File.join(@base_dir, "memory", @instance_id)
        @logs_dir = File.join(@base_dir, "logs", @instance_id)
      else
        # Default mode: backward compatible paths
        @workspace = File.join(@base_dir, "workspace/mortgages")
        @memory_dir = File.join(@base_dir, "memory")
        @logs_dir = File.join(@base_dir, "logs")
      end

      # Execution settings
      @max_parallel = ENV.fetch("MAX_PARALLEL", 3).to_i
      @max_fix_attempts = 3
      @claude_timeout = 180
      @claude_model = ENV.fetch("CLAUDE_MODEL", "opus")

      # Model selection: Opus for planning/specs and coding
      @planning_model = ENV.fetch("PLANNING_MODEL", "opus")
      @coding_model = ENV.fetch("CODING_MODEL", "opus")
      # Hybrid mode: planning model plans first, then coding model implements
      # Disabled by default since both now use opus
      @use_hybrid_coding = ENV.fetch("USE_HYBRID_CODING", "false") == "true"

      # Skill/plugin integration
      # Enable code review hook after layer 4 (Integration) completes
      @enable_code_review = ENV.fetch("ENABLE_CODE_REVIEW", "true") == "true"
      # Enable frontend design skill for React components (layer 3)
      @enable_frontend_skill = ENV.fetch("ENABLE_FRONTEND_SKILL", "true") == "true"

      # QA settings
      # QA mode: "explore" (Chromium browser exploration), "mcp" (Playwright MCP), "static" (generated tests)
      @qa_mode = ENV.fetch("QA_MODE", "explore")
      @qa_base_url = ENV.fetch("QA_BASE_URL", "http://localhost:3000")

      # Adversarial agent settings
      # Layer Critic: reviews each layer after completion
      @enable_layer_critic = ENV.fetch("ENABLE_LAYER_CRITIC", "true") == "true"
      @layer_critic_retry_on_reject = ENV.fetch("LAYER_CRITIC_RETRY_ON_REJECT", "true") == "true"

      # Red Team: security analysis after feature completion
      @enable_red_team = ENV.fetch("ENABLE_RED_TEAM", "true") == "true"
      @red_team_block_on_critical = ENV.fetch("RED_TEAM_BLOCK_ON_CRITICAL", "true") == "true"

      # Architecture Skeptic: reviews feature decomposition
      @enable_architecture_skeptic = ENV.fetch("ENABLE_ARCHITECTURE_SKEPTIC", "true") == "true"
      @architecture_skeptic_max_iterations = ENV.fetch("ARCHITECTURE_SKEPTIC_MAX_ITERATIONS", 2).to_i

      # Feature Spec Critic: reviews specs before building
      @enable_spec_critic = ENV.fetch("ENABLE_SPEC_CRITIC", "true") == "true"
      @spec_critic_auto_improve = ENV.fetch("SPEC_CRITIC_AUTO_IMPROVE", "true") == "true"

      # Feature Validation: user review of features before building
      @enable_feature_validation = ENV.fetch("ENABLE_FEATURE_VALIDATION", "true") == "true"

      # Debug Phase: interactive debugging after build completes
      @enable_debug_phase = ENV.fetch("ENABLE_DEBUG_PHASE", "true") == "true"

      @verbose = false

      ensure_directories
    end

    def state_file
      File.join(@memory_dir, "state.json")
    end

    def features_file
      File.join(@memory_dir, "features.json")
    end

    def test_dir
      File.join(@logs_dir, "tests")
    end

    def ensure_directories
      [@memory_dir, @workspace, @logs_dir, @comms_dir, @screenshots_dir, test_dir].compact.each do |dir|
        FileUtils.mkdir_p(dir)
      end

      # Snapshot inputs to instance memory (if instance mode)
      if @instance_id
        snapshot_goal
        snapshot_guidelines
      end
    end

    # Path to instance-local goal snapshot
    def instance_goal_file
      return nil unless @instance_id
      File.join(@memory_dir, "goal.txt")
    end

    # Copy the shared goal file to instance memory for isolation
    def snapshot_goal
      return unless @instance_id
      return unless File.exist?(@goal_file)
      return if File.exist?(instance_goal_file)  # Don't overwrite existing snapshot

      FileUtils.cp(@goal_file, instance_goal_file)
    end

    # Path to instance-local guidelines snapshot
    def instance_guidelines_dir
      return nil unless @instance_id
      File.join(@memory_dir, "guidelines")
    end

    # Copy guidelines to instance memory for isolation
    def snapshot_guidelines
      return unless @instance_id
      return unless File.directory?(@guidelines_dir)
      return if File.directory?(instance_guidelines_dir)  # Don't overwrite existing snapshot

      FileUtils.cp_r(@guidelines_dir, instance_guidelines_dir)
    end

    def load_goal
      # Prefer instance-local snapshot if it exists (for isolation)
      if @instance_id && instance_goal_file && File.exist?(instance_goal_file)
        return File.read(instance_goal_file).strip
      end

      # Fall back to shared goal file
      return nil unless File.exist?(@goal_file)
      File.read(@goal_file).strip
    end

    def load_guidelines
      # Prefer instance-local snapshot if it exists
      if @instance_id && instance_guidelines_dir
        instance_file = File.join(instance_guidelines_dir, "code_quality.md")
        return File.read(instance_file) if File.exist?(instance_file)
      end

      # Fall back to shared guidelines
      return nil unless File.exist?(@guidelines_file)
      File.read(@guidelines_file)
    end

    def to_h
      {
        workspace: @workspace,
        goal_file: @goal_file,
        context_dir: @context_dir,
        memory_dir: @memory_dir,
        logs_dir: @logs_dir,
        max_parallel: @max_parallel,
        max_fix_attempts: @max_fix_attempts
      }
    end
  end
end
