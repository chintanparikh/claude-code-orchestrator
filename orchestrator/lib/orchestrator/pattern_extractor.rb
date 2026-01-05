# frozen_string_literal: true

require 'json'

module Orchestrator
  # Extracts implementation patterns from the codebase, scoped to what's needed for the features being built.
  # This is task-scoped: we only extract patterns for layer types that appear in features.json
  class PatternExtractor
    # Map layer types to what patterns we need to extract
    # Keys should match layer types from features.json (case-insensitive matching applied)
    LAYER_TO_PATTERN_MAP = {
      # GraphQL patterns
      'graphql_mutation' => [:mutation_auth, :mutation_structure, :mutation_error_handling],
      'mutation' => [:mutation_auth, :mutation_structure, :mutation_error_handling],
      'graphql_type' => [:graphql_type],
      'type' => [:graphql_type],
      'graphql_query' => [:graphql_query, :resolver],
      'query' => [:graphql_query, :resolver],
      'graphql_base' => [:graphql_base, :mutation_auth],
      'resolver' => [:resolver],

      # Backend patterns
      'model' => [:model_validations, :model_associations, :model_callbacks],
      'database' => [:migration],
      'migration' => [:migration],
      'service' => [:service_object, :interactor],
      'controller' => [:controller],
      'api_route' => [:api_route],
      'handler' => [:handler],
      'config' => [:config_initializer],

      # Frontend patterns
      'component' => [:react_component, :component_props],
      'hook' => [:react_hook],
      'page' => [:page_component],

      # Testing patterns
      'test' => [:rspec_model, :rspec_service, :rspec_graphql, :vitest_component],
      'qa' => [:rspec_model, :rspec_service, :rspec_graphql, :vitest_component]
    }.freeze

    # Search patterns for finding examples in codebase
    PATTERN_SEARCH_CONFIG = {
      mutation_auth: {
        glob: 'app/graphql/mutations/**/*.rb',
        grep: 'def authorized\?',
        description: 'GraphQL mutation authorization pattern'
      },
      mutation_structure: {
        glob: 'app/graphql/mutations/**/*.rb',
        grep: 'class.*< Mutations::BaseMutation',
        description: 'GraphQL mutation class structure'
      },
      mutation_error_handling: {
        glob: 'app/graphql/mutations/**/*.rb',
        grep: 'errors:.*\[',
        description: 'GraphQL mutation error handling'
      },
      graphql_type: {
        glob: 'app/graphql/types/**/*.rb',
        grep: 'class.*< Types::BaseObject',
        description: 'GraphQL type definition'
      },
      graphql_query: {
        glob: 'app/graphql/queries/**/*.rb',
        grep: 'def resolve',
        description: 'GraphQL query resolver'
      },
      resolver: {
        glob: 'app/graphql/resolvers/**/*.rb',
        grep: 'class.*Resolver',
        description: 'GraphQL resolver pattern'
      },
      model_validations: {
        glob: 'app/models/**/*.rb',
        grep: 'validates ',
        description: 'ActiveRecord model validations'
      },
      model_associations: {
        glob: 'app/models/**/*.rb',
        grep: '(has_many|belongs_to|has_one)',
        description: 'ActiveRecord model associations'
      },
      model_callbacks: {
        glob: 'app/models/**/*.rb',
        grep: '(before_|after_)(save|create|update|destroy)',
        description: 'ActiveRecord model callbacks'
      },
      migration: {
        glob: 'db/migrate/**/*.rb',
        grep: 'def change',
        description: 'Database migration pattern'
      },
      service_object: {
        glob: 'app/services/**/*.rb',
        grep: 'def (call|run|execute|perform)',
        description: 'Service object pattern'
      },
      interactor: {
        glob: 'app/interactions/**/*.rb',
        grep: 'class.*< ActiveInteraction::Base',
        description: 'ActiveInteraction pattern'
      },
      controller: {
        glob: 'app/controllers/**/*.rb',
        grep: 'class.*Controller',
        description: 'Controller pattern'
      },
      api_route: {
        glob: 'app/controllers/api/**/*.rb',
        grep: 'def (index|show|create|update|destroy)',
        description: 'API route pattern'
      },
      handler: {
        glob: '**/*handler*.{rb,go,ts,js}',
        grep: '(func|def|function).*[Hh]andl',
        description: 'Handler pattern'
      },
      react_component: {
        glob: 'app/javascript/**/*.{tsx,jsx}',
        grep: '(export (default )?function|const.*: React\.FC)',
        description: 'React component pattern'
      },
      component_props: {
        glob: 'app/javascript/**/*.{tsx,jsx}',
        grep: '(interface.*Props|type.*Props)',
        description: 'React component props pattern'
      },
      react_hook: {
        glob: 'app/javascript/**/use*.{ts,tsx}',
        grep: 'export (function|const) use',
        description: 'React hook pattern'
      },
      page_component: {
        glob: 'app/javascript/**/pages/**/*.{tsx,jsx}',
        grep: 'export default',
        description: 'Page component pattern'
      },
      rspec_model: {
        glob: 'spec/models/**/*_spec.rb',
        grep: 'RSpec.describe',
        description: 'RSpec model spec pattern'
      },
      rspec_service: {
        glob: 'spec/{services,interactions}/**/*_spec.rb',
        grep: 'RSpec.describe',
        description: 'RSpec service spec pattern'
      },
      rspec_graphql: {
        glob: 'spec/graphql/**/*_spec.rb',
        grep: 'RSpec.describe',
        description: 'RSpec GraphQL spec pattern'
      },
      vitest_component: {
        glob: '**/*.{test,spec}.{ts,tsx}',
        grep: '(describe|it|test)\(',
        description: 'Vitest/Jest component test pattern'
      },
      graphql_base: {
        glob: 'app/graphql/**/{base_mutation,base_object,base_field}.rb',
        grep: 'class.*(BaseMutation|BaseObject|BaseField)',
        description: 'GraphQL base class patterns'
      },
      config_initializer: {
        glob: 'config/initializers/**/*.rb',
        grep: 'Rails.application',
        description: 'Rails initializer pattern'
      }
    }.freeze

    attr_reader :config, :logger, :workspace, :reference_dir

    def initialize(config: nil)
      @config = config || Orchestrator.config
      @workspace = @config.workspace
      @reference_dir = detect_reference_codebase
      @logger = Orchestrator.logger
    end

    # Find the actual codebase root inside the reference directory
    # The reference/ folder may contain a subdirectory with the actual codebase
    def detect_reference_codebase
      base_reference = File.join(@config.base_dir, 'reference')
      return nil unless File.directory?(base_reference)

      # Check if reference/ itself is a codebase (has app/ or src/)
      if codebase_root?(base_reference)
        return base_reference
      end

      # Look for codebase in subdirectories (e.g., reference/audrion/)
      Dir.children(base_reference).each do |child|
        child_path = File.join(base_reference, child)
        next unless File.directory?(child_path)
        next if child.start_with?('.')

        if codebase_root?(child_path)
          return child_path
        end
      end

      # Fallback to base reference directory
      base_reference
    end

    # Check if a directory looks like a codebase root
    def codebase_root?(dir)
      # Rails/Ruby indicators
      return true if File.exist?(File.join(dir, 'app'))
      return true if File.exist?(File.join(dir, 'Gemfile'))

      # Node/JS indicators
      return true if File.exist?(File.join(dir, 'src'))
      return true if File.exist?(File.join(dir, 'package.json'))

      # Go indicators
      return true if File.exist?(File.join(dir, 'go.mod'))

      false
    end

    # Main entry point: extract patterns needed for the given features
    # Returns patterns hash and saves to memory/patterns.json
    # Searches both the reference codebase and the current workspace
    def extract_for_features(features_data)
      logger.banner("PATTERN EXTRACTION")

      # Step 1: Identify which pattern types we need based on layer types
      needed_patterns = identify_needed_patterns(features_data)

      if needed_patterns.empty?
        logger.info("No specific patterns identified from layer types")
        return { patterns: {}, examples: {} }
      end

      logger.info("Patterns needed: #{needed_patterns.keys.join(', ')}")

      # Step 2: Extract examples for each needed pattern from both codebases
      # Priority: reference codebase first (canonical examples), then workspace
      patterns = {}
      examples = {}

      # Check which directories exist
      has_reference = @reference_dir && File.directory?(@reference_dir)
      has_workspace = @workspace && File.directory?(@workspace)

      # Log the actual directories being searched
      if has_reference
        logger.info("Reference codebase: #{@reference_dir}")
      else
        logger.warn("No reference codebase found")
      end

      if has_workspace
        logger.info("Workspace: #{@workspace}")
      end

      logger.info("Search order: #{[has_reference ? 'reference (priority)' : nil, has_workspace ? 'workspace' : nil].compact.join(' → ')}")

      needed_patterns.each do |pattern_type, config|
        logger.detail("  Extracting: #{pattern_type}")

        # Try reference codebase first (canonical examples)
        result = nil
        if has_reference
          result = extract_pattern(pattern_type, config, @reference_dir)
          if result[:found]
            result[:source] = 'reference'
            logger.detail("    Found in reference: #{result[:example_file]}")
          end
        end

        # If not found in reference, try workspace
        if (result.nil? || !result[:found]) && has_workspace
          result = extract_pattern(pattern_type, config, @workspace)
          if result[:found]
            result[:source] = 'workspace'
            logger.detail("    Found in workspace: #{result[:example_file]}")
          end
        end

        if result && result[:found]
          patterns[pattern_type] = {
            description: config[:description],
            files_found: result[:files].length,
            example_file: result[:example_file],
            source: result[:source]
          }
          examples[pattern_type] = result[:example_content]
        else
          logger.detail("    No examples found")
        end
      end

      # Step 3: Ask about ambiguous patterns (if multiple variants found)
      ambiguities = detect_ambiguities(patterns, examples)

      # Step 4: Save to memory dir
      output = {
        extracted_at: Time.now.iso8601,
        patterns: patterns,
        examples: examples,
        ambiguities: ambiguities
      }

      patterns_file = File.join(@config.memory_dir, 'patterns.json')
      File.write(patterns_file, JSON.pretty_generate(output))
      logger.ok("Patterns saved to: #{patterns_file}")

      # Also save a markdown version for easy reading
      save_patterns_markdown(output)

      output
    end

    # Load previously extracted patterns
    def load_patterns
      patterns_file = File.join(@config.memory_dir, 'patterns.json')
      return nil unless File.exist?(patterns_file)

      JSON.parse(File.read(patterns_file))
    rescue JSON::ParserError
      nil
    end

    # Get pattern examples for specific layer types (used by spec generator and layer prompts)
    def get_examples_for_types(layer_types)
      patterns_data = load_patterns
      return {} unless patterns_data

      relevant_patterns = {}
      layer_types.each do |layer_type|
        pattern_types = LAYER_TO_PATTERN_MAP[layer_type.to_s] || []
        pattern_types.each do |pt|
          pt_str = pt.to_s
          if patterns_data['examples']&.key?(pt_str)
            relevant_patterns[pt_str] = {
              description: patterns_data.dig('patterns', pt_str, 'description'),
              example: patterns_data['examples'][pt_str],
              source: patterns_data.dig('patterns', pt_str, 'source')
            }
          end
        end
      end

      relevant_patterns
    end

    private

    # Identify which patterns we need based on layer types in features
    def identify_needed_patterns(features_data)
      layer_types = Set.new

      features_data['features'].each do |feature|
        (feature['layers'] || []).each do |layer|
          layer_type = layer['type']&.downcase
          layer_types.add(layer_type) if layer_type
        end
      end

      logger.info("Layer types in features: #{layer_types.to_a.join(', ')}")

      needed = {}
      layer_types.each do |layer_type|
        pattern_types = LAYER_TO_PATTERN_MAP[layer_type] || []
        pattern_types.each do |pt|
          config = PATTERN_SEARCH_CONFIG[pt]
          needed[pt] = config if config
        end
      end

      needed
    end

    # Extract a specific pattern from a codebase directory
    def extract_pattern(pattern_type, config, base_dir = nil)
      base_dir ||= @workspace
      glob_pattern = config[:glob]
      grep_pattern = config[:grep]

      # Find files matching glob
      files = Dir.glob(File.join(base_dir, glob_pattern))
      return { found: false, files: [], example_file: nil, example_content: nil } if files.empty?

      # Filter to files containing the grep pattern
      # Exclude node_modules, vendor, etc.
      matching_files = files.select do |file|
        next false unless File.file?(file)
        next false if file.include?('/node_modules/')
        next false if file.include?('/vendor/')
        next false if file.include?('/.git/')

        content = File.read(file, encoding: 'UTF-8')
        content.match?(Regexp.new(grep_pattern, Regexp::IGNORECASE))
      rescue StandardError
        false
      end

      return { found: false, files: [], example_file: nil, example_content: nil } if matching_files.empty?

      # Pick the best example
      # Priority: files with richer pattern content (not just simple stubs)
      best_file = select_best_example(pattern_type, matching_files)

      # Read the example content
      example_content = File.read(best_file, encoding: 'UTF-8')

      # Truncate if too long (keep most relevant parts)
      if example_content.length > 3000
        example_content = truncate_to_relevant(example_content, grep_pattern)
      end

      relative_path = best_file.sub("#{base_dir}/", '')

      {
        found: true,
        files: matching_files.map { |f| f.sub("#{base_dir}/", '') },
        example_file: relative_path,
        example_content: example_content
      }
    end

    # Truncate content to keep the most relevant parts
    def truncate_to_relevant(content, grep_pattern)
      lines = content.lines
      return content if lines.length <= 100

      # Find lines matching the pattern
      pattern_regex = Regexp.new(grep_pattern, Regexp::IGNORECASE)
      match_indices = lines.each_with_index.select { |line, _| line.match?(pattern_regex) }.map(&:last)

      if match_indices.empty?
        # No matches, just take first 100 lines
        return lines.take(100).join + "\n# ... truncated ..."
      end

      # Build context around matches
      relevant_ranges = []
      match_indices.each do |idx|
        start_idx = [0, idx - 20].max
        end_idx = [lines.length - 1, idx + 30].min
        relevant_ranges << (start_idx..end_idx)
      end

      # Merge overlapping ranges
      merged = merge_ranges(relevant_ranges)

      # Extract those ranges
      result_lines = []
      merged.each_with_index do |range, i|
        result_lines << "# ... (lines #{range.first + 1}-#{range.last + 1}) ...\n" if i > 0
        result_lines.concat(lines[range])
      end

      result_lines.join
    end

    def merge_ranges(ranges)
      return ranges if ranges.empty?

      sorted = ranges.sort_by(&:first)
      merged = [sorted.first]

      sorted[1..].each do |range|
        if range.first <= merged.last.last + 5 # Allow small gaps
          merged[-1] = (merged.last.first..[merged.last.last, range.last].max)
        else
          merged << range
        end
      end

      merged
    end

    # Detect ambiguities where multiple different patterns exist
    def detect_ambiguities(patterns, examples)
      ambiguities = []

      # Check mutation auth patterns - common source of inconsistency
      if patterns[:mutation_auth] && patterns[:mutation_auth][:files_found] > 1
        # Look for different authorization approaches in both reference and workspace
        auth_files = []
        if @reference_dir && File.directory?(@reference_dir)
          auth_files += Dir.glob(File.join(@reference_dir, 'app/graphql/mutations/**/*.rb'))
        end
        if @workspace && File.directory?(@workspace)
          auth_files += Dir.glob(File.join(@workspace, 'app/graphql/mutations/**/*.rb'))
        end

        approaches = detect_auth_approaches(auth_files)

        if approaches.length > 1
          ambiguities << {
            pattern: 'mutation_auth',
            message: "Found #{approaches.length} different authorization approaches in mutations",
            approaches: approaches,
            question: 'Which authorization pattern should be used for new mutations?'
          }
        end
      end

      # Check service patterns - another common inconsistency
      if patterns[:service_object] || patterns[:interactor]
        if patterns[:service_object] && patterns[:interactor]
          ambiguities << {
            pattern: 'service_layer',
            message: 'Found both plain service objects and ActiveInteraction',
            question: 'Which service pattern should be used? (service objects vs ActiveInteraction)'
          }
        end
      end

      ambiguities
    end

    # Select the best example file from a list of candidates
    # Prefers files with richer patterns over simple stubs
    def select_best_example(pattern_type, files)
      # Pattern-specific scoring
      richness_patterns = PATTERN_RICHNESS_INDICATORS[pattern_type] || []

      scored_files = files.map do |file|
        content = File.read(file, encoding: 'UTF-8')
        size = content.length

        # Base score: prefer medium-sized files (not too small, not too large)
        # Optimal range: 500-3000 chars
        size_score = if size < 300
                       0 # Too small, likely a stub
                     elsif size < 500
                       1
                     elsif size <= 3000
                       3 # Sweet spot
                     elsif size <= 6000
                       2
                     else
                       1 # Too large, complex example
                     end

        # Richness score: count pattern indicators
        richness_score = richness_patterns.count do |pattern|
          content.match?(Regexp.new(pattern, Regexp::IGNORECASE))
        end

        # Total score
        total_score = size_score + (richness_score * 2)

        { file: file, score: total_score, size: size }
      rescue StandardError
        { file: file, score: 0, size: 0 }
      end

      # Pick highest score, break ties by preferring smaller files
      scored_files.max_by { |f| [f[:score], -f[:size]] }&.dig(:file) || files.first
    end

    # Patterns that indicate a richer, more complete example
    PATTERN_RICHNESS_INDICATORS = {
      mutation_auth: [
        'authorize_action',       # Actual authorization call
        'find_by\|find\(',        # Record lookup
        'current_user\|current_entity_user', # User context
        'policy',                 # Policy-based auth
      ],
      mutation_structure: [
        'argument ',              # Has arguments defined
        'field ',                 # Has return fields
        'def resolve',            # Has resolver
        'def authorized',         # Has authorization
      ],
      mutation_error_handling: [
        'outcome\.valid\?',       # Interaction result check
        'outcome\.errors',        # Error handling
        'rescue ',                # Exception handling
        'log_error',              # Error logging
      ],
      model_validations: [
        'validates_presence_of\|validates :.*presence',
        'validates_uniqueness_of\|validates :.*uniqueness',
        'validate :',             # Custom validations
      ],
      model_associations: [
        'has_many :',
        'belongs_to :',
        'has_one :',
        'dependent:',
      ],
      service_object: [
        'def call',
        'Result\.new\|Success\|Failure', # Result objects
        'transaction',            # DB transactions
      ],
      react_component: [
        'useState\|useEffect',    # React hooks
        'props\.',                # Props usage
        'return .*<',             # JSX return
      ],
    }.freeze

    # Detect different authorization approaches in mutations
    def detect_auth_approaches(files)
      approaches = Hash.new(0)

      files.each do |file|
        content = File.read(file, encoding: 'UTF-8')

        # Check for different auth patterns
        if content.match?(/def authorized\?.*find_.*\n.*authorize_action/m)
          approaches['memoized_finder_then_authorize'] += 1
        elsif content.match?(/def authorized\?.*authorize_action.*find/m)
          approaches['authorize_then_find'] += 1
        elsif content.match?(/def authorized\?.*\n.*true/m)
          approaches['simple_true'] += 1
        elsif content.match?(/def resolve.*authorize_action/m)
          approaches['authorize_in_resolve'] += 1
        end
      rescue StandardError
        next
      end

      approaches.select { |_, count| count > 0 }.keys
    end

    # Save a markdown version for human readability
    def save_patterns_markdown(data)
      md_file = File.join(@config.memory_dir, 'patterns.md')

      content = <<~MD
        # Extracted Codebase Patterns

        Generated: #{data[:extracted_at]}

        ## Summary

        #{data[:patterns].map { |k, v| "- **#{k}**: #{v[:files_found]} files found (example: `#{v[:example_file]}`)" }.join("\n")}

        #{data[:ambiguities].any? ? "## ⚠️ Ambiguities Detected\n\n#{data[:ambiguities].map { |a| "- **#{a[:pattern]}**: #{a[:message]}\n  - Question: #{a[:question]}" }.join("\n\n")}" : ""}

        ## Pattern Examples

        #{data[:examples].map { |k, v| "### #{k}\n\n```ruby\n#{v}\n```" }.join("\n\n")}
      MD

      File.write(md_file, content)
    end
  end
end
