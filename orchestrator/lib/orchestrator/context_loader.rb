# frozen_string_literal: true

module Orchestrator
  class ContextLoader
    SUPPORTED_EXTENSIONS = %w[md txt json graphql gql rb tsx ts js jsx csv yaml yml toml].freeze
    SUPPORTED_IMAGE_EXTENSIONS = %w[png jpg jpeg gif webp].freeze

    # Token budget defaults (approximate - 1 token ≈ 4 chars)
    DEFAULT_MAX_TOKENS = 12_000
    CHARS_PER_TOKEN = 4

    # Max images to include
    MAX_IMAGES = 10
    MAX_IMAGE_SIZE = 10 * 1024 * 1024 # 10MB

    attr_reader :context_dir, :reference_dir, :workspace, :logger, :context_indexer

    def initialize(context_dir: nil, reference_dir: nil, workspace: nil)
      @context_dir = context_dir || Orchestrator.config.context_dir
      @reference_dir = reference_dir || Orchestrator.config.reference_dir
      @workspace = workspace || Orchestrator.config.workspace
      @logger = Orchestrator.logger
      @context_indexer = ContextIndexer.new(context_dir: @context_dir, reference_dir: @reference_dir)
    end

    # =========================================================================
    # TOOL-BASED CONTEXT RETRIEVAL (preferred over build_full_context)
    # =========================================================================

    # Build lightweight context with index summary and retrieval instructions
    # This replaces build_full_context for interview and decomposition phases
    def build_indexed_context(include_workspace: true)
      parts = []

      # Index the context directory (creates summaries, doesn't load full content)
      ensure_context_indexed

      # Add context index summary (lightweight - just file names and descriptions)
      index_summary = @context_indexer.get_context_summary
      parts << index_summary unless index_summary.empty?

      # Add workspace summary (structure only, not full content)
      if include_workspace
        workspace_summary = scan_workspace_structure
        parts << workspace_summary unless workspace_summary.empty?
      end

      # Add tool instructions for retrieving more context
      parts << context_retrieval_instructions

      parts.join("\n\n")
    end

    # Ensure context is indexed (call once at start)
    def ensure_context_indexed(force: false)
      @context_indexer.build_index(force: force)
    end

    # Search context for relevant files (used by Claude via tool call)
    def search_context(query, limit: 10)
      results = @context_indexer.search(query, limit: limit)

      if results.empty?
        return "No context files found matching: #{query}"
      end

      output = ["=== CONTEXT SEARCH RESULTS for '#{query}' ==="]
      results.each do |result|
        desc = result[:meta]["description"] || "No description"
        output << "- #{result[:path]} (score: #{result[:score]}): #{desc}"
      end
      output << "\nUse read_context_file(path) to read full content of any file."

      output.join("\n")
    end

    # Read a specific context file (used by Claude via tool call)
    def read_context_file(relative_path)
      result = @context_indexer.read_file(relative_path)

      if result[:error]
        return "Error: #{result[:error]}"
      end

      <<~OUTPUT
        === CONTEXT FILE: #{result[:path]} ===
        Size: #{result[:size]} bytes

        #{result[:content]}
      OUTPUT
    end

    # Get list of context files by category
    def list_context_by_category(category = nil)
      index = @context_indexer.load_index
      return "Context not indexed yet" unless index

      if category
        files = index["categories"][category] || []
        return "No files in category: #{category}" if files.empty?

        output = ["=== CONTEXT FILES: #{category.upcase} ==="]
        files.each do |path|
          meta = index["files"][path]
          desc = meta&.dig("description") || "No description"
          output << "- #{path}: #{desc}"
        end
        output.join("\n")
      else
        output = ["=== CONTEXT CATEGORIES ==="]
        index["categories"].each do |cat, files|
          output << "- #{cat}: #{files.count} files"
        end
        output.join("\n")
      end
    end

    # Instructions for Claude on how to retrieve context
    def context_retrieval_instructions
      <<~INSTRUCTIONS
        === CONTEXT RETRIEVAL INSTRUCTIONS ===

        The context directory contains reference materials, examples, and documentation.
        Instead of loading everything upfront, use these methods to retrieve what you need:

        1. SEARCH: To find relevant files, search by topic:
           - "authentication patterns" - find auth-related code
           - "GraphQL setup" - find GraphQL configuration
           - "component examples" - find React component patterns

        2. READ: Once you find relevant files, read their full content:
           - Read specific files from the search results
           - Focus on files most relevant to the current task

        3. CATEGORIES: Files are organized by type:
           - model, service, component, hook, config, schema, documentation, test

        IMPORTANT: Only retrieve context that's directly relevant to the current question
        or task. Don't load everything - be selective and efficient.
      INSTRUCTIONS
    end

    # Scan workspace structure without loading full file contents
    # Generic across tech stacks - no hardcoded directories
    def scan_workspace_structure
      return "" unless File.directory?(@workspace)

      summary = ["=== WORKSPACE STRUCTURE ==="]

      # Dynamically discover directories (no hardcoding)
      # Find directories up to 3 levels deep, excluding common ignores
      ignore_patterns = %w[node_modules .git vendor tmp log coverage .bundle .cache __pycache__ .pytest_cache]

      all_dirs = Dir.glob(File.join(@workspace, "**/*"))
                    .select { |f| File.directory?(f) }
                    .reject { |f| ignore_patterns.any? { |p| f.include?(p) } }
                    .map { |d| d.sub("#{@workspace}/", "") }
                    .select { |d| d.count("/") <= 2 } # Max 3 levels deep

      # Group directories by file count
      all_dirs.take(30).each do |dir|
        full_path = File.join(@workspace, dir)
        count = Dir.glob(File.join(full_path, "*")).count { |f| File.file?(f) }
        summary << "  #{dir}/: #{count} files" if count > 0
      end

      # Check for various schema files (not just Rails)
      schema_patterns = [
        ["db/schema.rb", /create_table\s+"([^"]+)"/],                    # Rails
        ["prisma/schema.prisma", /model\s+(\w+)/],                       # Prisma
        ["**/schema.graphql", /type\s+(\w+)/],                           # GraphQL SDL
        ["models/**/*.py", /class\s+(\w+)/]                              # Django
      ]

      schema_patterns.each do |pattern, regex|
        files = pattern.include?("*") ? Dir.glob(File.join(@workspace, pattern)) : [File.join(@workspace, pattern)]
        files.each do |schema_file|
          next unless File.exist?(schema_file)

          entities = File.read(schema_file).scan(regex).flatten.uniq
          if entities.any?
            summary << "\n  Schema entities (#{File.basename(schema_file)}): #{entities.take(20).join(", ")}#{entities.count > 20 ? "..." : ""}"
          end
        end
      end

      summary.join("\n")
    end

    # Load images from context directory (paths only - Claude reads them via Read tool)
    # Returns array of { path:, name: }
    def load_images
      images = []

      # Find images in context/ directory (primary location for visual assets)
      if File.directory?(@context_dir)
        SUPPORTED_IMAGE_EXTENSIONS.each do |ext|
          Dir.glob(File.join(@context_dir, "**", "*.#{ext}")).each do |file|
            next unless File.file?(file)
            next if File.size(file) > MAX_IMAGE_SIZE

            images << {
              path: file,
              name: "context/#{file.sub("#{@context_dir}/", "")}"
            }
          end
        end
      end

      # Sort by filename and limit
      images.sort_by { |i| i[:name] }.take(MAX_IMAGES)
    end

    # Build scoped context for a specific feature and layer
    # This prevents context rot by only including relevant information
    def build_scoped_context(feature:, layer:, max_tokens: DEFAULT_MAX_TOKENS, dependencies: [])
      budget = TokenBudget.new(max_tokens)
      parts = []

      # Priority 1: Feature spec (50% of budget) - essential for the task
      feature_spec = load_feature_spec(feature["id"])
      if feature_spec
        spec_budget = max_tokens / 2
        parts << budget.allocate("FEATURE SPECIFICATION:\n#{feature_spec}", spec_budget)
      end

      # Priority 2: Layer-specific context (25% of budget)
      layer_context = layer_specific_context(layer)
      if layer_context && !layer_context.empty?
        layer_budget = max_tokens / 4
        parts << budget.allocate("LAYER CONTEXT:\n#{layer_context}", layer_budget)
      end

      # Priority 3: Dependency summaries (15% of budget) - minimal info about deps
      if dependencies.any?
        dep_budget = (max_tokens * 0.15).to_i
        dep_parts = []
        per_dep_budget = dep_budget / [dependencies.size, 1].max

        dependencies.each do |dep_id|
          summary = load_feature_summary(dep_id)
          dep_parts << summary if summary
        end

        unless dep_parts.empty?
          dep_context = "DEPENDENCY CONTEXT:\n#{dep_parts.join("\n\n")}"
          parts << budget.allocate(dep_context, dep_budget)
        end
      end

      # Priority 4: Essential patterns (10% of budget) - only critical patterns
      patterns = essential_patterns_for_layer(layer)
      if patterns && !patterns.empty?
        pattern_budget = (max_tokens * 0.1).to_i
        parts << budget.allocate("PATTERNS:\n#{patterns}", pattern_budget)
      end

      logger.detail("Context budget: #{budget.used}/#{max_tokens} tokens (#{budget.percent_used}%)")

      parts.compact.join("\n\n---\n\n")
    end

    # Load feature spec from memory
    def load_feature_spec(feature_id)
      spec_file = File.join(Orchestrator.config.memory_dir, "feature_specs", "#{feature_id}.md")
      return nil unless File.exist?(spec_file)

      File.read(spec_file)
    end

    # Load condensed feature summary (for dependencies)
    def load_feature_summary(feature_id)
      # First check for pre-generated summary
      summary_file = File.join(Orchestrator.config.memory_dir, "feature_summaries", "#{feature_id}.md")
      if File.exist?(summary_file)
        return File.read(summary_file)
      end

      # Fall back to extracting summary from spec
      spec = load_feature_spec(feature_id)
      return nil unless spec

      extract_summary_from_spec(spec)
    end

    # Get layer-specific context (minimal, focused)
    # Now tech-stack agnostic - dynamically determines relevant context
    def layer_specific_context(layer)
      layer_type = layer.is_a?(Hash) ? layer[:type]&.to_s : layer.to_s

      case layer_type
      when /database|migration|schema/i
        compact_schema_context
      when /model|entity/i
        compact_model_context
      when /graphql|resolver|mutation|query/i
        compact_api_context("graphql")
      when /api|controller|handler|route/i
        compact_api_context("rest")
      when /component|view|page|ui/i
        compact_frontend_context
      when /test|spec/i
        compact_test_context
      else
        nil
      end
    end

    # Essential patterns - now generic, driven by guidelines if available
    def essential_patterns_for_layer(layer)
      # Load patterns from guidelines if available
      guidelines_loader = GuidelinesLoader.new
      return guidelines_loader.load_all[0, 2000] if guidelines_loader.any?

      # Generic fallback patterns
      "- Follow existing codebase patterns and conventions\n- Check guidelines/ for project-specific rules"
    end

    # Build full context for Claude (called by feature decomposer)
    def build_full_context
      parts = []

      raw = load_raw_context
      parts << raw unless raw.empty?

      workspace_summary = scan_workspace
      parts << workspace_summary unless workspace_summary.empty?

      routes = discover_routes
      parts << routes unless routes.empty?

      graphql = discover_graphql_schema
      parts << graphql unless graphql.empty?

      components = discover_components
      parts << components unless components.empty?

      parts.join("\n\n")
    end

    private

    def extract_summary_from_spec(spec)
      # Extract just the overview and files section
      lines = spec.lines
      summary_lines = []

      in_relevant_section = false
      lines.each do |line|
        if line =~ /^##?\s*(Overview|Summary|Files|Key)/i
          in_relevant_section = true
        elsif line =~ /^##?\s/
          in_relevant_section = false
        end

        summary_lines << line if in_relevant_section
        break if summary_lines.size > 30 # Limit summary size
      end

      summary_lines.empty? ? spec.lines.take(20).join : summary_lines.join
    end

    def compact_schema_context
      # Look for schema files across tech stacks
      schema_patterns = [
        "db/schema.rb",           # Rails
        "prisma/schema.prisma",   # Prisma
        "**/schema.graphql",      # GraphQL SDL
        "**/*.sql"                # Raw SQL
      ]

      parts = []
      schema_patterns.each do |pattern|
        files = pattern.include?("*") ? Dir.glob(File.join(@workspace, pattern)).take(3) : [File.join(@workspace, pattern)]
        files.each do |schema_file|
          next unless File.exist?(schema_file)

          schema = File.read(schema_file)
          # Take first 3000 chars of schema
          parts << "SCHEMA (#{File.basename(schema_file)}):\n#{schema[0, 3000]}"
        end
      end

      parts.join("\n\n") unless parts.empty?
    end

    def compact_model_context
      # Look for models/entities across tech stacks
      model_patterns = [
        "app/models/**/*.rb",        # Rails
        "src/models/**/*.{ts,js}",   # Node.js
        "src/entities/**/*.{ts,js}", # TypeORM
        "models/**/*.py"             # Django/Python
      ]

      models = model_patterns.flat_map { |p| Dir.glob(File.join(@workspace, p)) }
                             .reject { |f| f.include?("application_record") || f.include?("base") }
                             .map { |f| f.sub("#{@workspace}/", "") }
                             .take(40)

      return nil if models.empty?
      "Available models/entities:\n#{models.join("\n")}"
    end

    def compact_api_context(style)
      parts = []

      if style == "graphql"
        # GraphQL patterns
        graphql_patterns = [
          "app/graphql/types/**/*.rb",       # Rails graphql-ruby
          "src/graphql/**/*.{ts,js}",        # Node.js
          "**/*.graphql"                     # SDL files
        ]

        types = graphql_patterns.flat_map { |p| Dir.glob(File.join(@workspace, p)) }
                                .map { |f| File.basename(f, File.extname(f)) }
                                .uniq.take(40)

        parts << "Available GraphQL types/resolvers: #{types.join(", ")}" if types.any?
      else
        # REST patterns
        controller_patterns = [
          "app/controllers/**/*.rb",         # Rails
          "src/routes/**/*.{ts,js}",         # Express
          "api/**/*.{py,go}",                # Python/Go
          "internal/handlers/**/*.go"        # Go internal
        ]

        endpoints = controller_patterns.flat_map { |p| Dir.glob(File.join(@workspace, p)) }
                                       .map { |f| File.basename(f, File.extname(f)) }
                                       .uniq.take(30)

        parts << "Available controllers/routes: #{endpoints.join(", ")}" if endpoints.any?
      end

      parts.join("\n") unless parts.empty?
    end

    def compact_frontend_context
      # Look for components across frameworks
      component_patterns = [
        "app/javascript/components/**/*.{tsx,jsx}",  # Rails
        "src/components/**/*.{tsx,jsx,vue,svelte}",  # Node.js
        "components/**/*.{tsx,jsx,vue,svelte}",      # Various
        "pages/**/*.{tsx,jsx,vue,svelte}"            # Pages
      ]

      components = component_patterns.flat_map { |p| Dir.glob(File.join(@workspace, p)) }
                                     .map { |f| f.sub("#{@workspace}/", "") }
                                     .take(40)

      return nil if components.empty?
      "Available components:\n#{components.join("\n")}"
    end

    def compact_test_context
      # Look for tests across frameworks
      test_patterns = [
        "spec/**/*_spec.rb",           # RSpec
        "test/**/*_test.rb",           # Minitest
        "test/**/*_test.go",           # Go
        "**/__tests__/**/*.{ts,js}",   # Jest
        "tests/**/*.py",               # Pytest
        "**/*.test.{ts,js,tsx,jsx}"    # Various JS
      ]

      tests = test_patterns.flat_map { |p| Dir.glob(File.join(@workspace, p)) }
                           .map { |f| f.sub("#{@workspace}/", "") }
                           .take(30)

      return nil if tests.empty?
      "Existing tests:\n#{tests.join("\n")}"
    end

    # Token budget helper class
    class TokenBudget
      attr_reader :max_tokens, :used

      def initialize(max_tokens)
        @max_tokens = max_tokens
        @used = 0
      end

      def allocate(content, budget)
        return nil if content.nil? || content.empty?

        estimated_tokens = content.length / CHARS_PER_TOKEN
        if estimated_tokens <= budget && (@used + estimated_tokens) <= @max_tokens
          @used += estimated_tokens
          content
        else
          # Truncate to fit budget
          available = [budget, @max_tokens - @used].min
          char_limit = available * CHARS_PER_TOKEN
          truncated = content[0, char_limit]
          truncated += "\n... [truncated]" if content.length > char_limit
          @used += available
          truncated
        end
      end

      def percent_used
        ((used.to_f / max_tokens) * 100).round(1)
      end
    end

    # Load all context files from context directory
    def load_raw_context
      return "" unless File.directory?(@context_dir)

      context = ""
      Dir.glob(File.join(@context_dir, "*")).each do |file|
        next unless File.file?(file)
        next if File.basename(file) == "README.md"
        next if file.include?("_processed")

        ext = File.extname(file).delete(".")
        next unless SUPPORTED_EXTENSIONS.include?(ext)

        context += "\n\n=== #{File.basename(file)} ===\n"
        context += File.read(file)
      end

      context
    end

    # Scan existing workspace for built code
    def scan_workspace
      return "" unless File.directory?(@workspace)

      file_patterns = %w[*.rb *.py *.js *.ts *.tsx *.jsx *.go *.rs *.java *.swift *.kt]
      file_count = file_patterns.sum { |p| Dir.glob(File.join(@workspace, "**", p)).count }

      return "" if file_count.zero?

      summary = "EXISTING WORKSPACE CODE (DO NOT RE-IMPLEMENT - build on top):\n\n"

      # Directory structure
      summary += "=== Project Structure ===\n"
      Dir.glob(File.join(@workspace, "**", "*"))
         .select { |f| File.directory?(f) }
         .reject { |f| f.include?("node_modules") || f.include?(".git") || f.include?("vendor") }
         .take(30)
         .each { |d| summary += "- #{d.sub(@workspace + "/", "")}/\n" }

      summary += "\n=== Source Files ===\n"
      file_patterns.flat_map { |p| Dir.glob(File.join(@workspace, "**", p)) }
                   .reject { |f| f.include?("node_modules") || f.include?(".git") }
                   .take(50)
                   .each { |f| summary += "- #{f.sub(@workspace + "/", "")}\n" }

      # Schema files
      schema_files = Dir.glob(File.join(@workspace, "**", "{schema.rb,schema.prisma,*.sql,schema.graphql}"))
                        .reject { |f| f.include?("node_modules") }
                        .take(10)

      unless schema_files.empty?
        summary += "\n=== Schema Files ===\n"
        schema_files.each { |f| summary += "- #{f.sub(@workspace + "/", "")}\n" }
      end

      # README
      readme = File.join(@workspace, "README.md")
      if File.exist?(readme)
        summary += "\n=== README Summary ===\n"
        summary += File.read(readme).lines.take(30).join
      end

      summary
    end

    # Get routes from various frameworks
    def discover_routes
      routes = []

      # Route files across tech stacks
      route_patterns = [
        ["config/routes.rb", "Rails Routes"],
        ["src/routes/**/*.{ts,js}", "Server Routes"],
        ["app/routes.py", "Flask Routes"],
        ["**/urls.py", "Django URLs"],
        ["app/javascript/**/Routes.tsx", "React Routes"],
        ["src/router/**/*.{ts,js,vue}", "Frontend Routes"],
        ["pages/**/*.{tsx,jsx,vue}", "Page Routes"]
      ]

      route_patterns.each do |pattern, label|
        files = pattern.include?("*") ? Dir.glob(File.join(@workspace, pattern)).take(5) : [File.join(@workspace, pattern)]
        files.each do |file|
          next unless File.exist?(file)

          content = File.read(file)
          routes << "=== #{label} (#{File.basename(file)}) ===\n#{content[0, 5000]}"
        end
      end

      routes.join("\n\n")
    end

    # Discover API schema (GraphQL or OpenAPI)
    def discover_graphql_schema
      schema_parts = []

      # GraphQL patterns across tech stacks
      graphql_patterns = [
        "app/graphql/types/query_type.rb",     # Rails graphql-ruby
        "app/graphql/types/mutation_type.rb",  # Rails graphql-ruby
        "src/graphql/schema.{ts,js}",          # Node.js
        "**/*.graphql"                         # SDL files
      ]

      graphql_patterns.each do |pattern|
        files = pattern.include?("*") ? Dir.glob(File.join(@workspace, pattern)).take(5) : [File.join(@workspace, pattern)]
        files.each do |file|
          next unless File.exist?(file)

          content = File.read(file)
          schema_parts << "=== GraphQL: #{File.basename(file)} ===\n#{content[0, 5000]}"
        end
      end

      # Also check for OpenAPI/Swagger
      openapi_files = Dir.glob(File.join(@workspace, "{openapi,swagger}.{yaml,yml,json}"))
      openapi_files.each do |file|
        content = File.read(file)
        schema_parts << "=== OpenAPI: #{File.basename(file)} ===\n#{content[0, 5000]}"
      end

      schema_parts.join("\n\n")
    end

    # Get component list from various frontend frameworks
    def discover_components
      component_patterns = [
        "app/javascript/components/**/*.{tsx,jsx}",  # Rails
        "src/components/**/*.{tsx,jsx,vue,svelte}",  # Node.js
        "components/**/*.{tsx,jsx,vue,svelte}",      # Various
        "app/**/components/**/*.{tsx,jsx}"           # Next.js app dir
      ]

      components = component_patterns.flat_map { |p| Dir.glob(File.join(@workspace, p)) }
                                     .map { |f| f.sub("#{@workspace}/", "") }
                                     .sort
                                     .uniq

      return "" if components.empty?

      "=== Frontend Components ===\n#{components.take(50).join("\n")}"
    end

  end
end
