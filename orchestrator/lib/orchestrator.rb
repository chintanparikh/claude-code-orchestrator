# frozen_string_literal: true

require "json"
require "open3"
require "fileutils"
require "parallel"
require "pastel"
require "tty-prompt"
require "tty-spinner"

# Main orchestrator module
module Orchestrator
  class Error < StandardError; end
  class ClaudeError < Error; end
  class ValidationError < Error; end
  class BuildError < Error; end
  class QAError < Error; end

  autoload :Logger, "orchestrator/logger"
  autoload :Config, "orchestrator/config"
  autoload :State, "orchestrator/state"
  autoload :Claude, "orchestrator/claude"
  autoload :WorktreeManager, "orchestrator/worktree_manager"
  autoload :InstanceManager, "orchestrator/instance_manager"
  autoload :TechStackDetector, "orchestrator/tech_stack_detector"
  autoload :GuidelinesLoader, "orchestrator/guidelines_loader"
  autoload :ContextLoader, "orchestrator/context_loader"
  autoload :ContextIndexer, "orchestrator/context_indexer"
  autoload :CodebaseAnalyzer, "orchestrator/codebase_analyzer"
  autoload :CodebaseExplorer, "orchestrator/codebase_explorer"
  autoload :FeatureDecomposer, "orchestrator/feature_decomposer"
  autoload :FeatureValidator, "orchestrator/feature_validator"
  autoload :FeatureSpecGenerator, "orchestrator/feature_spec_generator"
  autoload :PatternExtractor, "orchestrator/pattern_extractor"
  autoload :DecisionsLog, "orchestrator/decisions_log"
  autoload :Interviewer, "orchestrator/interviewer"
  autoload :FeatureQA, "orchestrator/feature_qa"
  autoload :BrowserExplorerQA, "orchestrator/browser_explorer_qa"
  autoload :PlaywrightMCP, "orchestrator/playwright_mcp"
  autoload :StatusDisplay, "orchestrator/status_display"
  autoload :SharedContext, "orchestrator/shared_context"
  autoload :Validator, "orchestrator/validator"
  autoload :QARunner, "orchestrator/qa_runner"
  autoload :TestGenerator, "orchestrator/test_generator"
  autoload :CodeReviewer, "orchestrator/code_reviewer"
  autoload :ArchitectureSkeptic, "orchestrator/architecture_skeptic"
  autoload :FeatureSpecCritic, "orchestrator/feature_spec_critic"
  autoload :UnifiedRunner, "orchestrator/unified_runner"
  autoload :DebugRunner, "orchestrator/debug_runner"
  autoload :CLI, "orchestrator/cli"

  # Core build components (formerly in Incremental module)
  autoload :DagExecutor, "orchestrator/dag_executor"
  autoload :Builder, "orchestrator/builder"
  autoload :IncrementalBuilder, "orchestrator/builder"
  autoload :IncrementalFeature, "orchestrator/incremental_feature"
  autoload :LayerDefinition, "orchestrator/layer_definition"
  autoload :Changeset, "orchestrator/changeset"
  autoload :LayerValidator, "orchestrator/layer_validator"
  autoload :LayerOutput, "orchestrator/layer_output"
  autoload :LayerCritic, "orchestrator/layer_critic"
  autoload :RedTeam, "orchestrator/red_team"
  autoload :RegressionQA, "orchestrator/regression_qa"

  VERSION = "1.0.0"

  class << self
    def root
      @root ||= File.expand_path("..", __dir__)
    end

    def logger
      @logger ||= Logger.new
    end

    def config
      @config ||= Config.new
    end

    def state
      @state ||= State.new
    end

    def pastel
      @pastel ||= Pastel.new
    end
  end
end
