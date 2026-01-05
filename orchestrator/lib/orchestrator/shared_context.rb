# frozen_string_literal: true

require "json"
require "fileutils"

module Orchestrator
  # Shared context for coordinating parallel subagents
  # This provides a central place for tracking:
  # - Created directories and their naming patterns
  # - Migrations that have been generated
  # - GraphQL types/mutations/queries that exist
  # - React components created
  class SharedContext
    CONTEXT_FILE = ".orchestrator_context.json"

    attr_reader :workspace, :mutex, :logger

    def initialize(workspace:)
      @workspace = workspace
      @mutex = Mutex.new
      @logger = Orchestrator.logger
      @context_path = File.join(workspace, CONTEXT_FILE)
      initialize_context
    end

    # Scan workspace to discover existing patterns
    def scan_workspace
      @mutex.synchronize do
        context = load_context

        # Scan GraphQL directories
        context["graphql"] = scan_graphql_patterns

        # Scan existing migrations
        context["migrations"] = scan_migrations

        # Scan React components
        context["components"] = scan_components

        # Record established conventions
        context["conventions"] = discover_conventions

        save_context(context)
        context
      end
    end

    # Get a summary of established patterns for Claude prompts
    def patterns_summary
      context = load_context

      summary = []

      if context["conventions"].any?
        summary << "ESTABLISHED DIRECTORY CONVENTIONS:"
        context["conventions"].each do |convention|
          summary << "  - #{convention}"
        end
      end

      if context["graphql"]["input_dir"]
        summary << "GraphQL Input Types Directory: #{context["graphql"]["input_dir"]}"
      end

      if context["migrations"].any?
        summary << "Existing Migrations: #{context["migrations"].count} files"
        summary << "  Latest: #{context["migrations"].last}" if context["migrations"].last
      end

      summary.join("\n")
    end

    # Record that a directory was created with a specific name
    def record_directory(path, type:)
      @mutex.synchronize do
        context = load_context
        context["directories"] ||= {}
        context["directories"][type] = path
        save_context(context)
        logger.detail("Recorded directory: #{type} => #{path}")
      end
    end

    # Record that a migration was generated
    def record_migration(name)
      @mutex.synchronize do
        context = load_context
        context["migrations"] ||= []
        context["migrations"] << name unless context["migrations"].include?(name)
        save_context(context)
        logger.detail("Recorded migration: #{name}")
      end
    end

    # Check if a pattern has been established
    def get_directory_pattern(type)
      context = load_context
      context["directories"]&.dig(type)
    end

    # Get the correct path for GraphQL inputs
    def graphql_inputs_path
      get_directory_pattern("graphql_inputs") || "app/graphql/types/inputs"
    end

    # Get the correct path for GraphQL mutations
    def graphql_mutations_path
      get_directory_pattern("graphql_mutations") || "app/graphql/mutations"
    end

    # Get context for a specific layer
    def layer_context(layer)
      context = load_context

      case layer
      when 0
        migration_context(context)
      when 1, 2
        graphql_context(context)
      when 3
        component_context(context)
      else
        ""
      end
    end

    private

    def initialize_context
      return if File.exist?(@context_path)

      initial_context = {
        "created_at" => Time.now.iso8601,
        "directories" => {},
        "migrations" => [],
        "graphql" => {},
        "components" => [],
        "conventions" => []
      }

      save_context(initial_context)
      scan_workspace
    end

    def load_context
      return {} unless File.exist?(@context_path)

      JSON.parse(File.read(@context_path))
    rescue JSON::ParserError
      {}
    end

    def save_context(context)
      context["updated_at"] = Time.now.iso8601
      File.write(@context_path, JSON.pretty_generate(context))
    end

    def scan_graphql_patterns
      graphql = {}

      # Find GraphQL input directory
      input_dirs = Dir.glob(File.join(@workspace, "app/graphql/types/input*"))
      if input_dirs.any?
        # Record what we find
        input_dirs.each do |dir|
          if File.directory?(dir)
            relative = dir.sub(@workspace + "/", "")
            graphql["input_dir"] = relative
            logger.detail("Found GraphQL inputs at: #{relative}")
          end
        end
      end

      # Find mutations directory
      mutation_dirs = Dir.glob(File.join(@workspace, "app/graphql/mutation*"))
      mutation_dirs.each do |dir|
        if File.directory?(dir)
          graphql["mutation_dir"] = dir.sub(@workspace + "/", "")
        end
      end

      # Find queries directory
      query_dirs = Dir.glob(File.join(@workspace, "app/graphql/quer*"))
      query_dirs.each do |dir|
        if File.directory?(dir)
          graphql["query_dir"] = dir.sub(@workspace + "/", "")
        end
      end

      graphql
    end

    def scan_migrations
      migration_dir = File.join(@workspace, "db/migrate")
      return [] unless File.directory?(migration_dir)

      Dir.glob(File.join(migration_dir, "*.rb")).map do |f|
        File.basename(f)
      end.sort
    end

    def scan_components
      components_dir = File.join(@workspace, "app/javascript/components")
      return [] unless File.directory?(components_dir)

      Dir.glob(File.join(components_dir, "**/*.tsx")).map do |f|
        f.sub(@workspace + "/", "")
      end
    end

    def discover_conventions
      conventions = []

      # Check GraphQL naming
      if Dir.exist?(File.join(@workspace, "app/graphql/types/inputs"))
        conventions << "GraphQL inputs use plural 'inputs/' directory"
      elsif Dir.exist?(File.join(@workspace, "app/graphql/types/input"))
        conventions << "WARNING: GraphQL inputs use singular 'input/' - should be 'inputs/'"
      end

      if Dir.exist?(File.join(@workspace, "app/graphql/mutations"))
        conventions << "GraphQL mutations use plural 'mutations/' directory"
      end

      conventions
    end

    def migration_context(context)
      lines = []

      if context["migrations"]&.any?
        lines << "EXISTING MIGRATIONS (#{context["migrations"].count} total):"
        lines << "  Latest migrations:"
        context["migrations"].last(5).each { |m| lines << "    - #{m}" }
        lines << ""
        lines << "CRITICAL: Use 'rails generate migration' to ensure unique timestamps"
      end

      lines.join("\n")
    end

    def graphql_context(context)
      lines = []

      if context["graphql"]["input_dir"]
        lines << "GRAPHQL INPUT DIRECTORY: #{context["graphql"]["input_dir"]}"
        lines << "  IMPORTANT: Use this exact path for new input types"
      else
        lines << "GRAPHQL INPUT DIRECTORY: app/graphql/types/inputs/"
        lines << "  (Use plural 'inputs', not singular 'input')"
      end

      if context["graphql"]["mutation_dir"]
        lines << "GRAPHQL MUTATION DIRECTORY: #{context["graphql"]["mutation_dir"]}"
      end

      lines.join("\n")
    end

    def component_context(context)
      return "" unless context["components"]&.any?

      lines = ["EXISTING REACT COMPONENTS:"]
      context["components"].first(20).each { |c| lines << "  - #{c}" }
      lines << "  ... and #{context["components"].count - 20} more" if context["components"].count > 20

      lines.join("\n")
    end
  end
end
