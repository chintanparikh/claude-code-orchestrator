# frozen_string_literal: true

module Orchestrator
  # Indexes context files and reference codebases for on-demand retrieval
  #
  # Two directories with different strategies:
  # - context/: Documents, images, specs, wireframes - simple file-by-file indexing
  # - reference/: Reference codebases - code-aware indexing with priority patterns
  class ContextIndexer
    INDEX_FILE = "context_index.json"

    # Limits
    MAX_FILE_SIZE = 100_000  # 100KB for text files
    MAX_REFERENCE_FILES = 200  # Limit reference codebase files
    MAX_FILES_PER_DIR = 20

    # Document extensions (for context/)
    DOCUMENT_EXTENSIONS = %w[md txt pdf].freeze
    IMAGE_EXTENSIONS = %w[png jpg jpeg gif webp svg].freeze
    DATA_EXTENSIONS = %w[json yaml yml toml csv xml].freeze

    # Code extensions (for reference/)
    CODE_EXTENSIONS = %w[rb ts tsx js jsx py go rs java graphql gql sql].freeze

    # All indexable extensions
    ALL_EXTENSIONS = (DOCUMENT_EXTENSIONS + IMAGE_EXTENSIONS + DATA_EXTENSIONS + CODE_EXTENSIONS).freeze

    # Priority patterns for reference codebases
    REFERENCE_PRIORITY_PATTERNS = [
      # Documentation first
      "**/README*", "**/CLAUDE*", "**/*.md",
      # Schemas and API
      "**/*.graphql", "**/*.gql", "**/schema.*",
      # Key config
      "**/package.json", "**/Gemfile", "**/*.yaml", "**/*.yml",
      # GraphQL code (high value)
      "**/graphql/**/*.rb", "**/graphql/**/*.ts",
      # Models and services
      "**/models/**/*.rb", "**/services/**/*.rb",
      # Components
      "**/components/**/*.tsx", "**/hooks/**/*.ts"
    ].freeze

    attr_reader :context_dir, :reference_dir, :index_path, :logger

    def initialize(context_dir: nil, reference_dir: nil)
      @context_dir = context_dir || Orchestrator.config.context_dir
      @reference_dir = reference_dir || Orchestrator.config.reference_dir
      @index_path = File.join(Orchestrator.config.memory_dir, INDEX_FILE)
      @logger = Orchestrator.logger
    end

    # Build or rebuild the context index
    def build_index(force: false)
      if File.exist?(@index_path) && !force
        existing = load_index
        if existing && !index_stale?(existing)
          logger.info("Context index is up to date")
          return existing
        end
      end

      logger.banner("INDEXING CONTEXT")

      index = {
        "version" => 2,
        "indexed_at" => Time.now.iso8601,
        "context" => { "files" => {}, "categories" => {} },
        "reference" => { "files" => {}, "categories" => {}, "codebases" => [] }
      }

      # Index context/ directory (documents, images)
      if File.directory?(@context_dir)
        logger.info("Indexing context/: #{@context_dir}")
        index["context"] = index_context_directory
      end

      # Index reference/ directory (codebases)
      if File.directory?(@reference_dir)
        logger.info("Indexing reference/: #{@reference_dir}")
        index["reference"] = index_reference_directory
      end

      save_index(index)

      total = index["context"]["files"].count + index["reference"]["files"].count
      logger.ok("Index complete: #{index["context"]["files"].count} context files, #{index["reference"]["files"].count} reference files")

      index
    end

    # Load existing index
    def load_index
      return nil unless File.exist?(@index_path)
      JSON.parse(File.read(@index_path))
    rescue JSON::ParserError => e
      logger.warn("Failed to parse context index: #{e.message}")
      nil
    end

    # Get a summary of what's available
    def get_context_summary
      index = load_index || build_index
      parts = []

      # Context summary
      if index["context"]["files"].any?
        parts << "=== CONTEXT FILES (documents, images, specs) ==="
        index["context"]["categories"].each do |cat, files|
          parts << "  #{cat}: #{files.count} files"
        end
        parts << ""
      end

      # Reference summary
      if index["reference"]["files"].any?
        parts << "=== REFERENCE CODEBASES ==="
        index["reference"]["codebases"].each do |codebase|
          parts << "  #{codebase["name"]}/: #{codebase["file_count"]} files"
          parts << "    #{codebase["description"]}"
        end
        parts << ""
        parts << "  Categories: #{index["reference"]["categories"].keys.join(", ")}"
      end

      parts << ""
      parts << "Use search_context(query) to find files, read_context_file(path) to read content."

      parts.join("\n")
    end

    # Search across both context and reference
    def search(query, limit: 10)
      index = load_index || build_index
      results = []
      query_terms = query.downcase.split(/\s+/)

      # Search context files
      index["context"]["files"].each do |path, meta|
        score = calculate_relevance(path, meta, query_terms)
        results << { path: "context/#{path}", meta: meta, score: score, source: "context" } if score > 0
      end

      # Search reference files
      index["reference"]["files"].each do |path, meta|
        score = calculate_relevance(path, meta, query_terms)
        results << { path: "reference/#{path}", meta: meta, score: score, source: "reference" } if score > 0
      end

      results.sort_by { |r| -r[:score] }.take(limit)
    end

    # Read a file from either directory
    def read_file(relative_path)
      # Determine which directory
      if relative_path.start_with?("context/")
        full_path = File.join(@context_dir, relative_path.sub("context/", ""))
      elsif relative_path.start_with?("reference/")
        full_path = File.join(@reference_dir, relative_path.sub("reference/", ""))
      else
        # Try both
        context_path = File.join(@context_dir, relative_path)
        reference_path = File.join(@reference_dir, relative_path)
        full_path = File.exist?(context_path) ? context_path : reference_path
      end

      unless File.exist?(full_path)
        return { error: "File not found: #{relative_path}" }
      end

      # Handle binary files
      ext = File.extname(full_path).delete(".").downcase
      if IMAGE_EXTENSIONS.include?(ext)
        return {
          path: relative_path,
          type: "image",
          size: File.size(full_path),
          message: "This is an image file. Use the Read tool to view it directly: #{full_path}"
        }
      end

      content = File.read(full_path)
      if content.length > 50_000
        content = content[0, 50_000] + "\n\n... [truncated]"
      end

      { path: relative_path, content: content, size: File.size(full_path) }
    end

    private

    # =========================================================================
    # CONTEXT DIRECTORY INDEXING (documents, images - simple file-by-file)
    # =========================================================================

    def index_context_directory
      files = {}
      categories = {}

      discover_context_files.each do |file|
        relative = file.sub("#{@context_dir}/", "")
        meta = index_document_file(file)
        next unless meta

        files[relative] = meta
        category = meta["type"]
        categories[category] ||= []
        categories[category] << relative
      end

      { "files" => files, "categories" => categories }
    end

    def discover_context_files
      return [] unless File.directory?(@context_dir)

      files = []
      Dir.glob(File.join(@context_dir, "**", "*")).each do |file|
        next unless File.file?(file)
        next if File.basename(file).start_with?(".")

        ext = File.extname(file).delete(".").downcase
        next unless ALL_EXTENSIONS.include?(ext) || ext.empty?

        # Skip large text files
        next if File.size(file) > MAX_FILE_SIZE && !IMAGE_EXTENSIONS.include?(ext)

        files << file
      end

      files.sort
    end

    def index_document_file(file_path)
      ext = File.extname(file_path).delete(".").downcase
      basename = File.basename(file_path)
      size = File.size(file_path)

      type = infer_document_type(file_path, ext)

      if IMAGE_EXTENSIONS.include?(ext)
        {
          "type" => type,
          "description" => describe_image(basename, ext, size),
          "size" => size,
          "binary" => true
        }
      else
        content = File.read(file_path)[0, 2000] rescue ""
        {
          "type" => type,
          "description" => extract_document_description(content, ext, basename),
          "size" => size,
          "keywords" => extract_keywords(content)
        }
      end
    end

    def infer_document_type(file_path, ext)
      basename = File.basename(file_path).downcase

      case ext
      when "md"
        if basename.include?("readme") then "readme"
        elsif basename.include?("api") then "api_doc"
        elsif basename.include?("spec") then "specification"
        else "documentation"
        end
      when "txt" then "documentation"
      when "pdf" then "document"
      when "png", "jpg", "jpeg", "gif", "webp" then "image"
      when "svg" then "vector"
      when "json" then "data"
      when "yaml", "yml" then "config"
      when "csv" then "data"
      else "other"
      end
    end

    def describe_image(basename, ext, size)
      name = basename.gsub(/[-_]/, " ").gsub(/\.\w+$/, "")
      size_str = size > 1_000_000 ? "#{(size / 1_000_000.0).round(1)}MB" : "#{(size / 1000.0).round(1)}KB"
      type = ext == "svg" ? "Vector" : "Image"
      "#{type}: #{name} (#{size_str})"
    end

    def extract_document_description(content, ext, basename)
      case ext
      when "md"
        # Get first heading or paragraph
        if match = content.match(/^#\s+(.+)$/m)
          match[1].strip[0, 100]
        else
          content.lines.find { |l| l.strip.length > 20 }&.strip&.[](0, 100) || basename
        end
      when "json"
        if content.include?('"name"') && content.include?('"version"')
          "Package configuration"
        else
          "JSON data"
        end
      else
        content.lines.first&.strip&.[](0, 100) || basename
      end
    end

    # =========================================================================
    # REFERENCE DIRECTORY INDEXING (codebases - code-aware with priorities)
    # =========================================================================

    def index_reference_directory
      files = {}
      categories = {}
      codebases = []

      # Find subdirectories (each is a codebase)
      Dir.glob(File.join(@reference_dir, "*")).each do |entry|
        next unless File.directory?(entry)

        codebase_name = File.basename(entry)
        logger.detail("  Indexing codebase: #{codebase_name}")

        codebase_files = discover_reference_files(entry)
        codebase_info = {
          "name" => codebase_name,
          "path" => entry,
          "file_count" => codebase_files.count,
          "description" => detect_codebase_type(entry)
        }
        codebases << codebase_info

        codebase_files.each do |file|
          relative = file.sub("#{@reference_dir}/", "")
          meta = index_code_file(file)
          next unless meta

          files[relative] = meta
          category = meta["type"]
          categories[category] ||= []
          categories[category] << relative
        end
      end

      { "files" => files, "categories" => categories, "codebases" => codebases }
    end

    def discover_reference_files(codebase_dir)
      all_files = []

      Dir.glob(File.join(codebase_dir, "**", "*")).each do |file|
        next unless File.file?(file)
        next if file.include?("node_modules")
        next if file.include?(".git/")
        next if file.include?("/vendor/")
        next if file.include?("/dist/")
        next if file.include?("/build/")
        next if File.basename(file).start_with?(".")
        next if File.size(file) > MAX_FILE_SIZE

        ext = File.extname(file).delete(".").downcase
        next unless ALL_EXTENSIONS.include?(ext)

        all_files << file
      end

      # If too many files, prioritize
      if all_files.count > MAX_REFERENCE_FILES
        prioritize_files(all_files, codebase_dir)
      else
        all_files.sort
      end
    end

    def prioritize_files(all_files, base_dir)
      priority_files = []

      REFERENCE_PRIORITY_PATTERNS.each do |pattern|
        Dir.glob(File.join(base_dir, pattern)).each do |file|
          next unless all_files.include?(file)
          priority_files << file unless priority_files.include?(file)
        end
        break if priority_files.count >= MAX_REFERENCE_FILES
      end

      # Fill remaining
      remaining = MAX_REFERENCE_FILES - priority_files.count
      if remaining > 0
        other = (all_files - priority_files).sort_by { |f| File.size(f) }
        priority_files.concat(other.take(remaining))
      end

      priority_files.sort
    end

    def detect_codebase_type(dir)
      if File.exist?(File.join(dir, "Gemfile"))
        "Ruby/Rails application"
      elsif File.exist?(File.join(dir, "package.json"))
        "JavaScript/TypeScript application"
      elsif File.exist?(File.join(dir, "requirements.txt"))
        "Python application"
      elsif File.exist?(File.join(dir, "go.mod"))
        "Go application"
      else
        "Reference codebase"
      end
    end

    def index_code_file(file_path)
      ext = File.extname(file_path).delete(".").downcase
      basename = File.basename(file_path)
      content = File.read(file_path)[0, 2000] rescue ""

      {
        "type" => infer_code_type(file_path, ext),
        "description" => extract_code_description(content, ext, basename),
        "size" => File.size(file_path),
        "keywords" => extract_keywords(content)
      }
    end

    def infer_code_type(file_path, ext)
      case ext
      when "rb"
        if file_path.include?("/models/") then "model"
        elsif file_path.include?("/services/") then "service"
        elsif file_path.include?("/graphql/mutations") then "mutation"
        elsif file_path.include?("/graphql/queries") then "query"
        elsif file_path.include?("/graphql/types") then "graphql_type"
        elsif file_path.include?("/graphql/") then "graphql"
        elsif file_path.include?("_spec.rb") then "test"
        else "ruby"
        end
      when "ts", "tsx"
        if file_path.include?("/components/") then "component"
        elsif file_path.include?("/hooks/") then "hook"
        elsif file_path.include?(".test.") then "test"
        else "typescript"
        end
      when "js", "jsx" then "javascript"
      when "graphql", "gql" then "schema"
      when "md" then "documentation"
      when "json", "yaml", "yml" then "config"
      else "other"
      end
    end

    def extract_code_description(content, ext, basename)
      # Try to get class/module name or first comment
      case ext
      when "rb"
        if match = content.match(/class\s+(\w+)/)
          "Ruby class: #{match[1]}"
        elsif match = content.match(/module\s+(\w+)/)
          "Ruby module: #{match[1]}"
        else
          basename
        end
      when "ts", "tsx", "js", "jsx"
        if match = content.match(/export\s+(?:default\s+)?(?:function|class|const)\s+(\w+)/)
          "Exports: #{match[1]}"
        else
          basename
        end
      else
        content.lines.first&.strip&.[](0, 80) || basename
      end
    end

    # =========================================================================
    # SHARED HELPERS
    # =========================================================================

    def extract_keywords(content)
      return [] if content.nil? || content.empty?

      words = []
      words += content.scan(/\b[A-Z][a-z]+(?:[A-Z][a-z]+)+\b/)  # CamelCase
      words += content.scan(/\b[a-z]+_[a-z_]+\b/)  # snake_case
      words.uniq.take(15)
    end

    def calculate_relevance(path, meta, query_terms)
      score = 0
      searchable = [
        path.downcase,
        meta["description"]&.downcase,
        meta["type"]&.downcase,
        (meta["keywords"] || []).join(" ").downcase
      ].compact.join(" ")

      query_terms.each do |term|
        score += 3 if path.downcase.include?(term)
        score += 1 if searchable.include?(term)
      end

      score
    end

    def index_stale?(index)
      indexed_at = Time.parse(index["indexed_at"]) rescue nil
      return true unless indexed_at
      (Time.now - indexed_at) > 3600  # Rebuild if older than 1 hour
    end

    def save_index(index)
      FileUtils.mkdir_p(File.dirname(@index_path))
      File.write(@index_path, JSON.pretty_generate(index))
    end
  end
end
