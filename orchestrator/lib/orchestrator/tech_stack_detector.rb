# frozen_string_literal: true

require 'time'

module Orchestrator
  # Detects tech stack from workspace by examining marker files
  # Does NOT determine layer types - that's Claude's job
  class TechStackDetector
    # Marker files that indicate specific technologies
    LANGUAGE_MARKERS = {
      "Gemfile" => :ruby,
      "package.json" => :javascript,
      "go.mod" => :go,
      "pyproject.toml" => :python,
      "requirements.txt" => :python,
      "setup.py" => :python,
      "Cargo.toml" => :rust,
      "pom.xml" => :java,
      "build.gradle" => :java,
      "build.gradle.kts" => :kotlin,
      "mix.exs" => :elixir,
      "composer.json" => :php,
      "*.csproj" => :csharp,
      "*.fsproj" => :fsharp,
      "Package.swift" => :swift,
      "pubspec.yaml" => :dart
    }.freeze

    # Framework markers (file paths that indicate specific frameworks)
    FRAMEWORK_MARKERS = {
      # Ruby frameworks
      "config/application.rb" => { language: :ruby, framework: :rails },
      "config.ru" => { language: :ruby, framework: :rack },
      "Gemfile" => { language: :ruby }, # Will be parsed for specific gems

      # Python frameworks
      "manage.py" => { language: :python, framework: :django },
      "app.py" => { language: :python, framework: :flask },
      "main.py" => { language: :python },
      "asgi.py" => { language: :python, framework: :fastapi },

      # JavaScript/TypeScript frameworks
      "next.config.js" => { language: :javascript, framework: :nextjs },
      "next.config.ts" => { language: :typescript, framework: :nextjs },
      "nuxt.config.js" => { language: :javascript, framework: :nuxt },
      "nuxt.config.ts" => { language: :typescript, framework: :nuxt },
      "svelte.config.js" => { language: :javascript, framework: :svelte },
      "angular.json" => { language: :typescript, framework: :angular },
      "remix.config.js" => { language: :javascript, framework: :remix },

      # Go frameworks
      "go.mod" => { language: :go },

      # Rust frameworks
      "Cargo.toml" => { language: :rust }
    }.freeze

    attr_reader :workspace, :logger

    def initialize(workspace, config: nil)
      @workspace = workspace
      @config = config || Orchestrator.config
      @logger = Orchestrator.logger
    end

    # Returns a hash describing the detected tech stack
    # Does NOT include layer types - Claude determines those
    # Caches results to memory to avoid redundant detection
    def detect
      # Check cache first
      cached = load_cached_detection
      if cached
        logger.info("Using cached tech stack detection")
        return cached
      end

      logger.info("Detecting tech stack in #{workspace}...")

      result = {
        languages: detect_languages,
        frameworks: detect_frameworks,
        package_managers: detect_package_managers,
        databases: detect_databases,
        testing: detect_testing,
        frontend: detect_frontend,
        api_style: detect_api_style,
        infrastructure: detect_infrastructure,
        raw_dependencies: load_dependencies,
        detected_at: Time.now.iso8601
      }

      # Cache the result
      save_cached_detection(result)

      log_detection_results(result)
      result
    end

    # Force fresh detection (ignores cache)
    def detect!
      clear_cache
      detect
    end

    # Clear the cached detection
    def clear_cache
      cache_file = tech_stack_cache_file
      File.delete(cache_file) if File.exist?(cache_file)
    end

    # Format detection results for prompt injection
    def format_for_prompt(detection = nil)
      detection ||= detect
      parts = []

      if detection[:languages].any?
        parts << "Languages: #{detection[:languages].join(", ")}"
      end

      if detection[:frameworks].any?
        frameworks = detection[:frameworks].map do |f|
          f[:version] ? "#{f[:name]} #{f[:version]}" : f[:name].to_s
        end
        parts << "Frameworks: #{frameworks.join(", ")}"
      end

      if detection[:frontend].any?
        parts << "Frontend: #{detection[:frontend].join(", ")}"
      end

      if detection[:api_style].any?
        parts << "API Style: #{detection[:api_style].join(", ")}"
      end

      if detection[:databases].any?
        parts << "Database: #{detection[:databases].join(", ")}"
      end

      if detection[:testing].any?
        parts << "Testing: #{detection[:testing].join(", ")}"
      end

      parts.join("\n")
    end

    private

    def detect_languages
      languages = Set.new

      LANGUAGE_MARKERS.each do |marker, language|
        if marker.include?("*")
          # Glob pattern
          pattern = File.join(workspace, marker)
          languages << language if Dir.glob(pattern).any?
        else
          languages << language if File.exist?(File.join(workspace, marker))
        end
      end

      # Also detect from file extensions
      extensions = Dir.glob(File.join(workspace, "**/*")).map { |f| File.extname(f) }.uniq
      languages << :ruby if extensions.include?(".rb")
      languages << :python if extensions.include?(".py")
      languages << :go if extensions.include?(".go")
      languages << :rust if extensions.include?(".rs")
      languages << :javascript if extensions.include?(".js") || extensions.include?(".jsx")
      languages << :typescript if extensions.include?(".ts") || extensions.include?(".tsx")
      languages << :java if extensions.include?(".java")
      languages << :kotlin if extensions.include?(".kt")
      languages << :swift if extensions.include?(".swift")
      languages << :elixir if extensions.include?(".ex") || extensions.include?(".exs")

      languages.to_a
    end

    def detect_frameworks
      frameworks = []

      FRAMEWORK_MARKERS.each do |marker, info|
        if File.exist?(File.join(workspace, marker))
          frameworks << { name: info[:framework], language: info[:language] } if info[:framework]
        end
      end

      # Parse Gemfile for Ruby frameworks
      gemfile = File.join(workspace, "Gemfile")
      if File.exist?(gemfile)
        content = File.read(gemfile)
        frameworks << { name: :rails, language: :ruby } if content.include?("'rails'") || content.include?('"rails"')
        frameworks << { name: :sinatra, language: :ruby } if content.include?("'sinatra'") || content.include?('"sinatra"')
        frameworks << { name: :hanami, language: :ruby } if content.include?("'hanami'") || content.include?('"hanami"')
      end

      # Parse package.json for JS frameworks
      package_json = File.join(workspace, "package.json")
      if File.exist?(package_json)
        begin
          pkg = JSON.parse(File.read(package_json))
          deps = (pkg["dependencies"] || {}).merge(pkg["devDependencies"] || {})

          frameworks << { name: :react, language: :javascript } if deps["react"]
          frameworks << { name: :vue, language: :javascript } if deps["vue"]
          frameworks << { name: :angular, language: :typescript } if deps["@angular/core"]
          frameworks << { name: :svelte, language: :javascript } if deps["svelte"]
          frameworks << { name: :express, language: :javascript } if deps["express"]
          frameworks << { name: :fastify, language: :javascript } if deps["fastify"]
          frameworks << { name: :nestjs, language: :typescript } if deps["@nestjs/core"]
          frameworks << { name: :nextjs, language: :javascript } if deps["next"]
          frameworks << { name: :remix, language: :javascript } if deps["@remix-run/react"]
        rescue JSON::ParserError
          # Ignore parse errors
        end
      end

      # Parse pyproject.toml or requirements.txt for Python frameworks
      detect_python_frameworks(frameworks)

      # Parse go.mod for Go frameworks
      detect_go_frameworks(frameworks)

      frameworks.uniq { |f| f[:name] }
    end

    def detect_python_frameworks(frameworks)
      pyproject = File.join(workspace, "pyproject.toml")
      requirements = File.join(workspace, "requirements.txt")

      content = ""
      content += File.read(pyproject) if File.exist?(pyproject)
      content += File.read(requirements) if File.exist?(requirements)

      return if content.empty?

      frameworks << { name: :django, language: :python } if content.include?("django")
      frameworks << { name: :flask, language: :python } if content.include?("flask")
      frameworks << { name: :fastapi, language: :python } if content.include?("fastapi")
      frameworks << { name: :tornado, language: :python } if content.include?("tornado")
      frameworks << { name: :pyramid, language: :python } if content.include?("pyramid")
    end

    def detect_go_frameworks(frameworks)
      go_mod = File.join(workspace, "go.mod")
      return unless File.exist?(go_mod)

      content = File.read(go_mod)
      frameworks << { name: :gin, language: :go } if content.include?("github.com/gin-gonic/gin")
      frameworks << { name: :echo, language: :go } if content.include?("github.com/labstack/echo")
      frameworks << { name: :fiber, language: :go } if content.include?("github.com/gofiber/fiber")
      frameworks << { name: :chi, language: :go } if content.include?("github.com/go-chi/chi")
    end

    def detect_package_managers
      managers = []

      managers << :bundler if File.exist?(File.join(workspace, "Gemfile.lock"))
      managers << :npm if File.exist?(File.join(workspace, "package-lock.json"))
      managers << :yarn if File.exist?(File.join(workspace, "yarn.lock"))
      managers << :pnpm if File.exist?(File.join(workspace, "pnpm-lock.yaml"))
      managers << :pip if File.exist?(File.join(workspace, "requirements.txt"))
      managers << :poetry if File.exist?(File.join(workspace, "poetry.lock"))
      managers << :cargo if File.exist?(File.join(workspace, "Cargo.lock"))
      managers << :go_modules if File.exist?(File.join(workspace, "go.sum"))
      managers << :maven if File.exist?(File.join(workspace, "pom.xml"))
      managers << :gradle if File.exist?(File.join(workspace, "build.gradle")) || File.exist?(File.join(workspace, "build.gradle.kts"))
      managers << :composer if File.exist?(File.join(workspace, "composer.lock"))

      managers
    end

    def detect_databases
      databases = []

      # Check config files
      database_yml = File.join(workspace, "config/database.yml")
      if File.exist?(database_yml)
        content = File.read(database_yml)
        databases << :postgresql if content.include?("postgresql") || content.include?("postgres")
        databases << :mysql if content.include?("mysql")
        databases << :sqlite if content.include?("sqlite")
      end

      # Check for Prisma
      if File.exist?(File.join(workspace, "prisma/schema.prisma"))
        databases << :prisma
        content = File.read(File.join(workspace, "prisma/schema.prisma"))
        databases << :postgresql if content.include?("postgresql")
        databases << :mysql if content.include?("mysql")
        databases << :sqlite if content.include?("sqlite")
        databases << :mongodb if content.include?("mongodb")
      end

      # Check dependencies for ORMs
      gemfile = File.join(workspace, "Gemfile")
      if File.exist?(gemfile)
        content = File.read(gemfile)
        databases << :postgresql if content.include?("pg")
        databases << :mysql if content.include?("mysql2")
        databases << :sqlite if content.include?("sqlite3")
        databases << :mongodb if content.include?("mongoid")
        databases << :redis if content.include?("redis")
      end

      package_json = File.join(workspace, "package.json")
      if File.exist?(package_json)
        begin
          pkg = JSON.parse(File.read(package_json))
          deps = (pkg["dependencies"] || {}).merge(pkg["devDependencies"] || {})

          databases << :postgresql if deps["pg"]
          databases << :mysql if deps["mysql"] || deps["mysql2"]
          databases << :mongodb if deps["mongoose"] || deps["mongodb"]
          databases << :redis if deps["redis"] || deps["ioredis"]
          databases << :sqlite if deps["better-sqlite3"] || deps["sqlite3"]
        rescue JSON::ParserError
          # Ignore
        end
      end

      databases.uniq
    end

    def detect_testing
      testing = []

      # Ruby testing
      if File.directory?(File.join(workspace, "spec"))
        testing << :rspec
      end
      if File.directory?(File.join(workspace, "test"))
        testing << :minitest
      end

      # JavaScript testing
      testing << :jest if File.exist?(File.join(workspace, "jest.config.js")) || File.exist?(File.join(workspace, "jest.config.ts"))
      testing << :vitest if File.exist?(File.join(workspace, "vitest.config.js")) || File.exist?(File.join(workspace, "vitest.config.ts"))
      testing << :mocha if File.exist?(File.join(workspace, "mocharc.json")) || File.exist?(File.join(workspace, ".mocharc.js"))
      testing << :cypress if File.exist?(File.join(workspace, "cypress.config.js")) || File.exist?(File.join(workspace, "cypress.config.ts"))
      testing << :playwright if File.exist?(File.join(workspace, "playwright.config.js")) || File.exist?(File.join(workspace, "playwright.config.ts"))

      # Python testing
      testing << :pytest if File.exist?(File.join(workspace, "pytest.ini")) || File.exist?(File.join(workspace, "pyproject.toml"))

      # Go testing (built-in, check for test files)
      testing << :go_test if Dir.glob(File.join(workspace, "**/*_test.go")).any?

      testing.uniq
    end

    def detect_frontend
      frontend = []

      package_json = File.join(workspace, "package.json")
      if File.exist?(package_json)
        begin
          pkg = JSON.parse(File.read(package_json))
          deps = (pkg["dependencies"] || {}).merge(pkg["devDependencies"] || {})

          frontend << :react if deps["react"]
          frontend << :vue if deps["vue"]
          frontend << :angular if deps["@angular/core"]
          frontend << :svelte if deps["svelte"]
          frontend << :solid if deps["solid-js"]
          frontend << :preact if deps["preact"]

          # CSS frameworks
          frontend << :tailwind if deps["tailwindcss"]
          frontend << :bootstrap if deps["bootstrap"]
          frontend << :sass if deps["sass"] || deps["node-sass"]
          frontend << :styled_components if deps["styled-components"]
          frontend << :emotion if deps["@emotion/react"]

          # Bundlers
          frontend << :vite if deps["vite"]
          frontend << :webpack if deps["webpack"]
          frontend << :esbuild if deps["esbuild"]
          frontend << :parcel if deps["parcel"]
          frontend << :rollup if deps["rollup"]

          # State management
          frontend << :redux if deps["redux"] || deps["@reduxjs/toolkit"]
          frontend << :zustand if deps["zustand"]
          frontend << :mobx if deps["mobx"]

          # TypeScript
          frontend << :typescript if deps["typescript"]
        rescue JSON::ParserError
          # Ignore
        end
      end

      frontend.uniq
    end

    def detect_api_style
      api_styles = []

      # Check for GraphQL
      gemfile = File.join(workspace, "Gemfile")
      if File.exist?(gemfile)
        content = File.read(gemfile)
        api_styles << :graphql if content.include?("graphql")
      end

      package_json = File.join(workspace, "package.json")
      if File.exist?(package_json)
        begin
          pkg = JSON.parse(File.read(package_json))
          deps = (pkg["dependencies"] || {}).merge(pkg["devDependencies"] || {})

          api_styles << :graphql if deps["graphql"] || deps["apollo-server"] || deps["@apollo/server"]
          api_styles << :trpc if deps["@trpc/server"]
          api_styles << :grpc if deps["@grpc/grpc-js"]
        rescue JSON::ParserError
          # Ignore
        end
      end

      # Check for GraphQL directory
      api_styles << :graphql if File.directory?(File.join(workspace, "app/graphql")) ||
                                Dir.glob(File.join(workspace, "**/*.graphql")).any?

      # Check for OpenAPI/Swagger
      api_styles << :openapi if File.exist?(File.join(workspace, "openapi.yaml")) ||
                                File.exist?(File.join(workspace, "swagger.yaml")) ||
                                File.exist?(File.join(workspace, "openapi.json"))

      # Default to REST if we have controllers/routes but no specific API style detected
      if api_styles.empty?
        has_api = File.directory?(File.join(workspace, "app/controllers")) ||
                  File.directory?(File.join(workspace, "routes")) ||
                  File.directory?(File.join(workspace, "src/routes")) ||
                  File.directory?(File.join(workspace, "api"))
        api_styles << :rest if has_api
      end

      api_styles.uniq
    end

    def detect_infrastructure
      infra = []

      infra << :docker if File.exist?(File.join(workspace, "Dockerfile")) ||
                          File.exist?(File.join(workspace, "docker-compose.yml")) ||
                          File.exist?(File.join(workspace, "docker-compose.yaml"))

      infra << :kubernetes if File.directory?(File.join(workspace, "k8s")) ||
                              Dir.glob(File.join(workspace, "**/*.yaml")).any? { |f| File.read(f).include?("apiVersion:") rescue false }

      infra << :terraform if Dir.glob(File.join(workspace, "**/*.tf")).any?

      infra << :github_actions if File.directory?(File.join(workspace, ".github/workflows"))
      infra << :circleci if File.exist?(File.join(workspace, ".circleci/config.yml"))
      infra << :gitlab_ci if File.exist?(File.join(workspace, ".gitlab-ci.yml"))

      infra
    end

    def load_dependencies
      deps = {}

      # Load Gemfile dependencies
      gemfile_lock = File.join(workspace, "Gemfile.lock")
      if File.exist?(gemfile_lock)
        deps[:ruby] = parse_gemfile_lock(gemfile_lock)
      end

      # Load package.json dependencies
      package_json = File.join(workspace, "package.json")
      if File.exist?(package_json)
        begin
          pkg = JSON.parse(File.read(package_json))
          deps[:javascript] = {
            dependencies: pkg["dependencies"] || {},
            devDependencies: pkg["devDependencies"] || {}
          }
        rescue JSON::ParserError
          # Ignore
        end
      end

      # Load go.mod dependencies
      go_mod = File.join(workspace, "go.mod")
      if File.exist?(go_mod)
        deps[:go] = parse_go_mod(go_mod)
      end

      deps
    end

    def parse_gemfile_lock(path)
      content = File.read(path)
      gems = {}

      in_specs = false
      content.each_line do |line|
        if line.strip == "specs:"
          in_specs = true
          next
        end

        if in_specs && line.match?(/^\s{4}(\S+)\s+\((.+)\)/)
          match = line.match(/^\s{4}(\S+)\s+\((.+)\)/)
          gems[match[1]] = match[2]
        end

        in_specs = false if in_specs && !line.start_with?("  ")
      end

      gems
    end

    def parse_go_mod(path)
      content = File.read(path)
      modules = {}

      in_require = false
      content.each_line do |line|
        if line.strip.start_with?("require (")
          in_require = true
          next
        end

        if line.strip == ")"
          in_require = false
          next
        end

        if in_require && line.match?(/^\s+(\S+)\s+(\S+)/)
          match = line.match(/^\s+(\S+)\s+(\S+)/)
          modules[match[1]] = match[2]
        end

        # Single-line require
        if line.match?(/^require\s+(\S+)\s+(\S+)/)
          match = line.match(/^require\s+(\S+)\s+(\S+)/)
          modules[match[1]] = match[2]
        end
      end

      modules
    end

    def log_detection_results(result)
      logger.ok("Tech stack detected:")
      logger.detail("  Languages: #{result[:languages].join(", ")}") if result[:languages].any?

      if result[:frameworks].any?
        frameworks = result[:frameworks].map { |f| f[:name] }.join(", ")
        logger.detail("  Frameworks: #{frameworks}")
      end

      logger.detail("  Frontend: #{result[:frontend].join(", ")}") if result[:frontend].any?
      logger.detail("  API: #{result[:api_style].join(", ")}") if result[:api_style].any?
      logger.detail("  Database: #{result[:databases].join(", ")}") if result[:databases].any?
      logger.detail("  Testing: #{result[:testing].join(", ")}") if result[:testing].any?
    end

    def tech_stack_cache_file
      File.join(@config.memory_dir, "tech_stack_cache.json")
    end

    def load_cached_detection
      cache_file = tech_stack_cache_file
      return nil unless File.exist?(cache_file)

      data = JSON.parse(File.read(cache_file), symbolize_names: true)

      # Validate cache is not too old (1 hour max)
      if data[:detected_at]
        detected_time = Time.parse(data[:detected_at])
        return nil if Time.now - detected_time > 3600 # 1 hour
      end

      # Symbolize framework names
      if data[:frameworks]
        data[:frameworks] = data[:frameworks].map do |f|
          { name: f[:name]&.to_sym, language: f[:language]&.to_sym }
        end
      end

      # Symbolize other arrays
      [:languages, :package_managers, :databases, :testing, :frontend, :api_style, :infrastructure].each do |key|
        data[key] = data[key]&.map(&:to_sym) || []
      end

      data
    rescue JSON::ParserError, ArgumentError
      nil
    end

    def save_cached_detection(result)
      cache_file = tech_stack_cache_file
      FileUtils.mkdir_p(File.dirname(cache_file))
      File.write(cache_file, JSON.pretty_generate(result))
    rescue StandardError => e
      logger.warn("Failed to cache tech stack detection: #{e.message}")
    end
  end
end
