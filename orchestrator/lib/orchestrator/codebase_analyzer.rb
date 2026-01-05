# frozen_string_literal: true

module Orchestrator
  # Analyzes an existing codebase to understand its structure, patterns, and integration points
  # Used in incremental mode before planning new features
  # Now tech-stack agnostic - uses TechStackDetector for framework detection
  class CodebaseAnalyzer
    attr_reader :workspace, :logger, :config, :tech_stack_detector

    # Analysis result structure
    AnalysisResult = Struct.new(
      :structure,        # Directory and file structure
      :patterns,         # Detected patterns (services, components, etc.)
      :entry_points,     # Key entry points (routes, APIs, etc.)
      :dependencies,     # External dependencies (gems, npm packages)
      :test_coverage,    # Existing test structure
      :conventions,      # Detected naming/coding conventions
      keyword_init: true
    )

    def initialize(workspace: nil)
      @workspace = workspace || Orchestrator.config.workspace
      @logger = Orchestrator.logger
      @config = Orchestrator.config
      @tech_stack_detector = TechStackDetector.new(@workspace)
    end

    # Run full codebase analysis
    def analyze
      logger.info("Analyzing codebase: #{@workspace}")

      logger.detail("  → Scanning directory structure...")
      structure = analyze_structure
      file_count = structure[:file_counts]&.values&.sum || 0
      logger.detail("    Found #{file_count} files in #{structure[:directories]&.count || 0} directories")

      logger.detail("  → Detecting patterns...")
      patterns = detect_patterns

      logger.detail("  → Finding entry points...")
      entry_points = find_entry_points

      logger.detail("  → Analyzing dependencies...")
      dependencies = analyze_dependencies

      logger.detail("  → Analyzing test structure...")
      test_coverage = analyze_test_structure

      logger.detail("  → Detecting conventions...")
      conventions = detect_conventions

      result = AnalysisResult.new(
        structure: structure,
        patterns: patterns,
        entry_points: entry_points,
        dependencies: dependencies,
        test_coverage: test_coverage,
        conventions: conventions
      )

      # Save analysis to memory
      save_analysis(result)

      logger.ok("Codebase analysis complete")
      result
    end

    # Analyze directory structure
    def analyze_structure
      structure = {
        root: @workspace,
        directories: {},
        file_counts: {},
        key_files: []
      }

      # Walk the directory tree
      Dir.glob(File.join(@workspace, "**/*")).each do |path|
        next if should_ignore?(path)

        relative = path.sub("#{@workspace}/", "")

        if File.directory?(path)
          # Track directories
          depth = relative.count("/")
          structure[:directories][relative] = {
            depth: depth,
            type: classify_directory(relative)
          }
        else
          # Count files by extension
          ext = File.extname(path).delete(".")
          structure[:file_counts][ext] ||= 0
          structure[:file_counts][ext] += 1

          # Track key files
          if key_file?(relative)
            structure[:key_files] << relative
          end
        end
      end

      structure
    end

    # Detect architectural patterns
    def detect_patterns
      patterns = {
        backend: detect_backend_patterns,
        frontend: detect_frontend_patterns,
        api: detect_api_patterns,
        services: detect_service_patterns,
        models: detect_model_patterns
      }

      patterns
    end

    # Find entry points (routes, APIs, main components) - generic across tech stacks
    def find_entry_points
      entry_points = {
        routes: [],
        api_endpoints: [],
        components: [],
        jobs: [],
        services: []
      }

      # Routes - various frameworks
      route_files = [
        "config/routes.rb",                    # Rails
        "src/routes/**/*.{ts,js}",             # Node.js
        "routes/**/*.{py,go}",                 # Python/Go
        "app/routes.py",                       # Flask
        "urls.py",                             # Django
        "internal/routes/**/*.go"              # Go internal
      ]
      route_files.each do |pattern|
        matches = pattern.include?("*") ? Dir.glob(File.join(@workspace, pattern)) : [File.join(@workspace, pattern)]
        matches.each do |file|
          next unless File.exist?(file)

          entry_points[:routes] += parse_routes_file(file)
        end
      end

      # GraphQL schemas
      graphql_patterns = [
        "app/graphql/**/*_schema.rb",          # Rails GraphQL
        "src/graphql/**/*.{ts,js}",            # Node.js GraphQL
        "**/*.graphql"                         # GraphQL schema files
      ]
      graphql_patterns.each do |pattern|
        Dir.glob(File.join(@workspace, pattern)).each do |file|
          entry_points[:api_endpoints] << { type: "graphql", file: file.sub("#{@workspace}/", "") }
        end
      end

      # Frontend entry points - various frameworks
      frontend_patterns = [
        "app/javascript/packs/*.{js,jsx,ts,tsx}",      # Rails Webpacker
        "app/javascript/entrypoints/*.{js,jsx,ts,tsx}", # Rails with Vite
        "src/index.{js,jsx,ts,tsx}",                   # Create React App / Vite
        "src/main.{js,ts}",                            # Vue/Vite
        "src/App.{jsx,tsx,vue,svelte}",                # Main app component
        "pages/**/*.{jsx,tsx,vue,svelte}",             # Next.js/Nuxt pages
        "app/**/page.{jsx,tsx}"                        # Next.js App Router
      ]
      frontend_patterns.each do |pattern|
        Dir.glob(File.join(@workspace, pattern)).each do |file|
          entry_points[:components] << file.sub("#{@workspace}/", "")
        end
      end

      # Background jobs - various frameworks
      job_patterns = [
        "app/jobs/**/*.rb",                    # Rails ActiveJob
        "src/jobs/**/*.{ts,js}",               # Node.js
        "workers/**/*.{py,rb}",                # Sidekiq/Celery
        "tasks/**/*.{py,go}"                   # Python/Go tasks
      ]
      job_patterns.each do |pattern|
        Dir.glob(File.join(@workspace, pattern)).each do |file|
          entry_points[:jobs] << extract_class_or_module_name(file)
        end
      end
      entry_points[:jobs].compact!

      # Services
      entry_points[:services] = detect_service_patterns.map { |s| s[:name] }.compact

      entry_points
    end

    # Analyze external dependencies
    def analyze_dependencies
      deps = {
        ruby: [],
        javascript: [],
        system: []
      }

      # Gemfile
      gemfile = File.join(@workspace, "Gemfile")
      if File.exist?(gemfile)
        deps[:ruby] = parse_gemfile(gemfile)
      end

      # package.json
      package_json = File.join(@workspace, "package.json")
      if File.exist?(package_json)
        deps[:javascript] = parse_package_json(package_json)
      end

      deps
    end

    # Analyze test structure
    def analyze_test_structure
      test_info = {
        framework: nil,
        directories: [],
        file_count: 0,
        patterns: []
      }

      # RSpec
      if File.directory?(File.join(@workspace, "spec"))
        test_info[:framework] = "rspec"
        test_info[:directories] << "spec"
        test_info[:file_count] = Dir.glob(File.join(@workspace, "spec/**/*_spec.rb")).count

        # Detect test patterns
        test_info[:patterns] = detect_test_patterns("spec")
      end

      # Minitest
      if File.directory?(File.join(@workspace, "test"))
        test_info[:framework] ||= "minitest"
        test_info[:directories] << "test"
        test_info[:file_count] += Dir.glob(File.join(@workspace, "test/**/*_test.rb")).count
      end

      # Jest/React testing
      jest_config = File.join(@workspace, "jest.config.js")
      if File.exist?(jest_config)
        test_info[:patterns] << "jest"
      end

      test_info
    end

    # Detect coding conventions
    def detect_conventions
      conventions = {
        naming: detect_naming_conventions,
        structure: detect_structural_conventions,
        style: detect_style_conventions
      }

      conventions
    end

    # Get a summary suitable for LLM context
    def summary_for_context
      analysis = load_analysis
      return nil unless analysis

      <<~SUMMARY
        ## Codebase Analysis

        ### Structure
        - Root: #{analysis[:structure][:root]}
        - Key directories: #{analysis[:structure][:directories].keys.take(20).join(", ")}
        - File types: #{analysis[:structure][:file_counts].map { |k, v| "#{k}: #{v}" }.join(", ")}

        ### Patterns Detected
        - Backend: #{analysis[:patterns][:backend].keys.join(", ")}
        - Frontend: #{analysis[:patterns][:frontend].keys.join(", ")}
        - Services: #{analysis[:patterns][:services].count} services found

        ### Entry Points
        - Routes: #{analysis[:entry_points][:routes].count} routes
        - API: #{analysis[:entry_points][:api_endpoints].count} endpoints
        - Components: #{analysis[:entry_points][:components].count} entry components

        ### Test Coverage
        - Framework: #{analysis[:test_coverage][:framework]}
        - Test files: #{analysis[:test_coverage][:file_count]}

        ### Conventions
        #{analysis[:conventions][:naming].map { |k, v| "- #{k}: #{v}" }.join("\n")}
      SUMMARY
    end

    private

    def should_ignore?(path)
      ignore_patterns = %w[
        node_modules .git vendor tmp log coverage
        .bundle .cache .idea .vscode
      ]
      ignore_patterns.any? { |p| path.include?(p) }
    end

    def classify_directory(path)
      # Generic directory classification that works across tech stacks
      case path
      # Models/Entities (various frameworks)
      when /models?|entities?|domain/i then :models
      # Controllers/Handlers/Routes
      when /controllers?|handlers?|routes?|api/i then :controllers
      # Services/Business logic
      when /services?|interactors?|use_?cases?/i then :services
      # Background jobs
      when /jobs?|workers?|queues?/i then :jobs
      # GraphQL
      when /graphql|gql/i then :graphql
      # Frontend components
      when /components?|views?|pages?|ui/i then :components
      # Frontend general
      when /javascript|typescript|frontend|client|src\/app/i then :frontend
      # Tests
      when /spec|test|__tests__|e2e|cypress|playwright/i then :tests
      # Database/Migrations
      when /db|database|migrations?|prisma|schema/i then :database
      # Configuration
      when /config|settings?|\.config/i then :config
      # Library/Shared code
      when /lib|shared|common|utils?|helpers?/i then :library
      else :other
      end
    end

    def key_file?(path)
      # Generic key file patterns that work across tech stacks
      key_patterns = %w[
        Gemfile Gemfile.lock package.json package-lock.json yarn.lock pnpm-lock.yaml
        go.mod go.sum Cargo.toml Cargo.lock pyproject.toml requirements.txt
        schema.rb schema.prisma routes.rb
        application.rb database.yml
        README.md CLAUDE.md
        Dockerfile docker-compose.yml docker-compose.yaml
        .env.example .env.sample
        tsconfig.json jsconfig.json
        vite.config.js vite.config.ts webpack.config.js
        jest.config.js vitest.config.ts playwright.config.ts
        .eslintrc.js .eslintrc.json .prettierrc
        .rubocop.yml
      ]
      key_patterns.any? { |p| path.end_with?(p) }
    end

    def detect_backend_patterns
      # Use TechStackDetector for consistent detection
      detected = @tech_stack_detector.detect
      patterns = {}

      # Map detected frameworks to patterns
      detected[:frameworks].each do |fw|
        patterns[fw[:name]] = true
      end

      # Languages
      detected[:languages].each do |lang|
        patterns[lang] = true
      end

      # API style
      detected[:api_style].each do |style|
        patterns[style] = true
      end

      patterns
    end

    def detect_frontend_patterns
      # Use TechStackDetector for consistent detection
      detected = @tech_stack_detector.detect
      patterns = {}

      detected[:frontend].each do |tech|
        patterns[tech] = true
      end

      patterns
    end

    def detect_api_patterns
      # Use TechStackDetector for consistent detection
      detected = @tech_stack_detector.detect
      patterns = {}

      if detected[:api_style].any?
        patterns[:primary] = detected[:api_style].first
      end

      patterns
    end

    def detect_service_patterns
      services = []

      # Search for services in common locations across tech stacks
      service_patterns = [
        "app/services/**/*.rb",         # Rails
        "src/services/**/*.{ts,js}",    # Node.js
        "services/**/*.{py,go,rs}",     # Python/Go/Rust
        "lib/services/**/*.rb",         # Ruby lib
        "internal/services/**/*.go",    # Go internal
        "pkg/services/**/*.go"          # Go pkg
      ]

      service_patterns.each do |pattern|
        Dir.glob(File.join(@workspace, pattern)).each do |file|
          name = extract_class_or_module_name(file)
          services << {
            name: name,
            file: file.sub("#{@workspace}/", ""),
            type: classify_service(file)
          }
        end
      end

      services
    end

    def detect_model_patterns
      models = []

      # Search for models/entities in common locations across tech stacks
      model_patterns = [
        "app/models/**/*.rb",           # Rails
        "src/models/**/*.{ts,js}",      # Node.js
        "src/entities/**/*.{ts,js}",    # TypeORM
        "models/**/*.{py,go}",          # Python/Go
        "internal/models/**/*.go",      # Go internal
        "domain/**/*.{ts,js,rb,py}",    # Domain-driven design
        "prisma/schema.prisma"          # Prisma
      ]

      model_patterns.each do |pattern|
        Dir.glob(File.join(@workspace, pattern)).each do |file|
          # Skip base/application files
          basename = File.basename(file)
          next if basename.match?(/^(application_record|base|index)\./i)

          name = extract_class_or_module_name(file)
          models << {
            name: name,
            file: file.sub("#{@workspace}/", ""),
            associations: extract_associations(file)
          }
        end
      end

      models
    end

    def detect_rails_version
      gemfile_lock = File.join(@workspace, "Gemfile.lock")
      return nil unless File.exist?(gemfile_lock)

      content = File.read(gemfile_lock)
      match = content.match(/rails \((\d+\.\d+\.\d+)\)/)
      match ? match[1] : nil
    end

    def detect_graphql_style
      # Check if using graphql-ruby class-based or legacy
      query_type = File.join(@workspace, "app/graphql/types/query_type.rb")
      return :unknown unless File.exist?(query_type)

      content = File.read(query_type)
      if content.include?("< Types::BaseObject") || content.include?("< GraphQL::Schema::Object")
        :class_based
      else
        :legacy
      end
    end

    def parse_routes_file(file)
      routes = []
      content = File.read(file)
      ext = File.extname(file)

      case ext
      when ".rb"
        # Rails routes
        content.scan(/resources?\s+:(\w+)/).flatten.each do |resource|
          routes << { type: :resource, name: resource }
        end
        content.scan(/(?:get|post|put|patch|delete)\s+['"]([^'"]+)['"]/).flatten.each do |path|
          routes << { type: :route, path: path }
        end
      when ".ts", ".js"
        # Express/Node.js routes
        content.scan(/(?:router|app)\.(get|post|put|patch|delete)\s*\(\s*['"]([^'"]+)['"]/).each do |method, path|
          routes << { type: :route, method: method, path: path }
        end
      when ".py"
        # Flask/Django routes
        content.scan(/@(?:app|blueprint)\.route\s*\(\s*['"]([^'"]+)['"]/).flatten.each do |path|
          routes << { type: :route, path: path }
        end
        # Django urlpatterns
        content.scan(/path\s*\(\s*['"]([^'"]+)['"]/).flatten.each do |path|
          routes << { type: :route, path: path }
        end
      when ".go"
        # Go routes (various routers)
        content.scan(/\.(GET|POST|PUT|PATCH|DELETE|Handle)\s*\(\s*['"]([^'"]+)['"]/).each do |method, path|
          routes << { type: :route, method: method.downcase, path: path }
        end
      end

      routes.take(50) # Limit for context size
    rescue StandardError
      []
    end

    def parse_gemfile(file)
      gems = []
      content = File.read(file)

      content.scan(/gem\s+['"]([^'"]+)['"](?:,\s*['"]([^'"]+)['"])?/).each do |name, version|
        gems << { name: name, version: version }
      end

      gems
    end

    def parse_package_json(file)
      deps = []
      content = JSON.parse(File.read(file))

      (content["dependencies"] || {}).each do |name, version|
        deps << { name: name, version: version, type: :runtime }
      end

      (content["devDependencies"] || {}).each do |name, version|
        deps << { name: name, version: version, type: :dev }
      end

      deps
    rescue JSON::ParserError
      []
    end

    def detect_test_patterns(dir)
      patterns = []
      spec_dir = File.join(@workspace, dir)

      patterns << "factories" if File.directory?(File.join(spec_dir, "factories"))
      patterns << "fixtures" if File.directory?(File.join(spec_dir, "fixtures"))
      patterns << "support" if File.directory?(File.join(spec_dir, "support"))
      patterns << "system_specs" if File.directory?(File.join(spec_dir, "system"))
      patterns << "request_specs" if File.directory?(File.join(spec_dir, "requests"))

      patterns
    end

    def detect_naming_conventions
      conventions = {}

      # Check model naming - generic patterns
      model_patterns = ["app/models/**/*.rb", "src/models/**/*.{ts,js}", "models/**/*.py"]
      model_files = model_patterns.flat_map { |p| Dir.glob(File.join(@workspace, p)) }
      if model_files.any?
        ruby_files = model_files.select { |f| f.end_with?(".rb") }
        ts_files = model_files.select { |f| f.end_with?(".ts", ".js") }

        if ruby_files.any?
          conventions[:models] = ruby_files.all? { |f| File.basename(f) =~ /^[a-z_]+\.rb$/ } ? :snake_case : :mixed
        elsif ts_files.any?
          conventions[:models] = ts_files.all? { |f| File.basename(f) =~ /^[A-Z]/ } ? :pascal_case : :mixed
        end
      end

      # Check component naming - generic patterns
      component_patterns = [
        "app/javascript/components/**/*.{tsx,jsx}",
        "src/components/**/*.{tsx,jsx,vue,svelte}"
      ]
      component_files = component_patterns.flat_map { |p| Dir.glob(File.join(@workspace, p)) }
      if component_files.any?
        conventions[:components] = component_files.all? { |f| File.basename(f) =~ /^[A-Z]/ } ? :pascal_case : :mixed
      end

      conventions
    end

    def detect_structural_conventions
      conventions = {}

      # Service object pattern - check various locations
      service_dirs = ["app/services", "src/services", "services", "lib/services"]
      conventions[:service_objects] = service_dirs.any? { |d| File.directory?(File.join(@workspace, d)) }

      # Interactors/Use cases
      interactor_dirs = ["app/interactors", "src/use_cases", "src/interactors", "use_cases"]
      conventions[:interactors] = interactor_dirs.any? { |d| File.directory?(File.join(@workspace, d)) }

      # Form objects
      form_dirs = ["app/forms", "src/forms", "forms"]
      conventions[:form_objects] = form_dirs.any? { |d| File.directory?(File.join(@workspace, d)) }

      # Repository pattern
      repo_dirs = ["app/repositories", "src/repositories", "repositories"]
      conventions[:repositories] = repo_dirs.any? { |d| File.directory?(File.join(@workspace, d)) }

      conventions
    end

    def detect_style_conventions
      conventions = {}

      # Rubocop
      if File.exist?(File.join(@workspace, ".rubocop.yml"))
        conventions[:rubocop] = true
      end

      # ESLint
      if File.exist?(File.join(@workspace, ".eslintrc.js")) ||
         File.exist?(File.join(@workspace, ".eslintrc.json"))
        conventions[:eslint] = true
      end

      # Prettier
      if File.exist?(File.join(@workspace, ".prettierrc")) ||
         File.exist?(File.join(@workspace, "prettier.config.js"))
        conventions[:prettier] = true
      end

      conventions
    end

    def extract_class_name(file)
      extract_class_or_module_name(file)
    end

    def extract_class_or_module_name(file)
      content = File.read(file)
      ext = File.extname(file)

      case ext
      when ".rb"
        # Ruby class or module
        match = content.match(/(?:class|module)\s+(\w+)/)
        match ? match[1] : File.basename(file, ext).split("_").map(&:capitalize).join
      when ".ts", ".js", ".tsx", ".jsx"
        # TypeScript/JavaScript - look for export default class/function or named exports
        match = content.match(/export\s+(?:default\s+)?(?:class|function)\s+(\w+)/)
        match ||= content.match(/export\s+const\s+(\w+)/)
        match ? match[1] : File.basename(file, ext).split(/[-_]/).map(&:capitalize).join
      when ".py"
        # Python class
        match = content.match(/class\s+(\w+)/)
        match ? match[1] : File.basename(file, ext).split("_").map(&:capitalize).join
      when ".go"
        # Go - look for type struct or package main func
        match = content.match(/type\s+(\w+)\s+struct/)
        match ||= content.match(/func\s+(\w+)\s*\(/)
        match ? match[1] : File.basename(file, ext).split("_").map(&:capitalize).join
      else
        # Default: convert filename to class name
        File.basename(file, ext).split(/[-_]/).map(&:capitalize).join
      end
    rescue StandardError
      File.basename(file, File.extname(file))
    end

    def classify_service(file)
      content = File.read(file)
      if content.include?("def call")
        :callable
      elsif content.include?("def perform")
        :performable
      else
        :basic
      end
    rescue StandardError
      :unknown
    end

    def extract_associations(file)
      associations = []
      content = File.read(file)

      content.scan(/(has_many|has_one|belongs_to|has_and_belongs_to_many)\s+:(\w+)/).each do |type, name|
        associations << { type: type, name: name }
      end

      associations
    rescue StandardError
      []
    end

    def save_analysis(result)
      analysis_file = File.join(@config.memory_dir, "codebase_analysis.json")
      FileUtils.mkdir_p(File.dirname(analysis_file))

      # Convert to hash for JSON serialization
      data = {
        analyzed_at: Time.now.iso8601,
        workspace: @workspace,
        structure: result.structure,
        patterns: result.patterns,
        entry_points: result.entry_points,
        dependencies: result.dependencies,
        test_coverage: result.test_coverage,
        conventions: result.conventions
      }

      File.write(analysis_file, JSON.pretty_generate(data))
      logger.detail("Analysis saved to: #{analysis_file}")
    end

    def load_analysis
      analysis_file = File.join(@config.memory_dir, "codebase_analysis.json")
      return nil unless File.exist?(analysis_file)

      JSON.parse(File.read(analysis_file), symbolize_names: true)
    rescue JSON::ParserError
      nil
    end
  end
end
