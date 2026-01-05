# frozen_string_literal: true

module Orchestrator
  # Generates detailed implementation specs for each feature
  # Uses multi-pass approach to handle large context
  # Analyzes existing code before generating specs to avoid duplication
  class FeatureSpecGenerator
    MAX_CHUNK_SIZE = 80_000 # chars per chunk for extraction
    MAX_CONTEXT_PER_FEATURE = 60_000 # max combined context for final spec
    MAX_RETRIES = 3
    RETRY_DELAY = 30 # seconds

    # Error patterns that indicate a failed spec
    ERROR_PATTERNS = [
      /rate_limit_error/i,
      /API Error: 429/i,
      /API Error: 5\d\d/i,
      /Prompt is too long/i,
      /Claude call timed out/i,
      /Claude call failed/i
    ].freeze

    attr_reader :config, :claude, :logger, :context_loader, :pattern_extractor, :goal

    def initialize(config: nil, goal: nil)
      @config = config || Orchestrator.config
      @claude = Claude.new
      @logger = Orchestrator.logger
      @context_loader = ContextLoader.new
      @workspace = @config.workspace
      @pattern_extractor = PatternExtractor.new(config: @config)
      @goal = goal || @config.load_goal || ""
    end

    # Use AI to enumerate files that match the goal scope for this feature
    # This is dynamic and works across different codebases/structures
    def enumerate_scope_files(feature)
      return [] if @goal.strip.empty?

      # Check if goal contains scope keywords that suggest we need to enumerate files
      goal_lower = @goal.downcase
      has_scope_keywords = goal_lower.match?(/\b(each|every|all)\b.*\b(mutation|type|model|endpoint|controller|handler|component|service)\b/i)

      return [] unless has_scope_keywords

      workspace_abs = File.expand_path(@workspace)
      feature_name = feature["name"]

      prompt = <<~PROMPT
        You need to find ALL files in the codebase that match a specific scope for a feature.

        WORKSPACE: #{workspace_abs}

        GOAL (defines the scope):
        #{@goal}

        FEATURE:
        Name: #{feature_name}
        ID: #{feature["id"]}
        Description: #{feature["description"]}

        The goal mentions applying changes to "each" or "all" of something (mutations, types, models, etc.).
        Your task is to find ALL files in this codebase that:
        1. Match the scope defined in the goal (e.g., "each mutation" = all mutation files)
        2. Are relevant to this specific feature (e.g., "Borrower Authorization" = borrower-related files)

        INSTRUCTIONS:
        1. Use Glob to find files matching the scope pattern
        2. Filter to only files related to this feature's domain
        3. Return ONLY a JSON array of file paths, nothing else

        OUTPUT FORMAT (JSON array only, no explanation):
        ["path/to/file1.rb", "path/to/file2.rb"]

        If no files match, return: []
      PROMPT

      response = analyze_with_claude_code(prompt, workspace_abs)

      # Extract JSON array from response
      if response =~ /\[([^\]]*)\]/m
        json_str = "[#{::Regexp.last_match(1)}]"
        begin
          files = JSON.parse(json_str)
          return files.select { |f| f.is_a?(String) && !f.empty? }
        rescue JSON::ParserError
          []
        end
      end

      []
    rescue StandardError => e
      logger.warn("Failed to enumerate scope files for #{feature["name"]}: #{e.message}")
      []
    end

    # Analyze existing code in workspace for a feature using Claude Code
    # Returns a summary of what's already implemented
    def analyze_existing_code(feature)
      workspace_abs = File.expand_path(@workspace)

      # Build search terms from the feature
      feature_name = feature["name"]
      feature_id = feature["id"]
      keywords = extract_keywords(feature)
      files_mentioned = extract_files_from_layers(feature["layers"] || [])

      # IMPORTANT: Enumerate files that match goal scope for this feature
      scope_files = enumerate_scope_files(feature)
      if scope_files.any?
        files_mentioned = (files_mentioned + scope_files).uniq
        logger.detail("  Found #{scope_files.count} files matching goal scope for #{feature_name}")
      end

      # Build scope-aware guidance
      scope_guidance = if scope_files.any?
                         <<~SCOPE
                           IMPORTANT - GOAL SCOPE:
                           The overall goal requires changes to: "#{@goal.lines.first&.strip}"

                           This feature MUST address ALL of these files (#{scope_files.count} total):
                           #{scope_files.map { |f| "- #{f}" }.join("\n")}

                           Make sure your analysis covers EVERY file listed above.
                         SCOPE
                       else
                         ""
                       end

      prompt = <<~PROMPT
        You are analyzing an existing codebase to understand what has already been implemented for a feature.

        WORKSPACE: #{workspace_abs}

        FEATURE TO ANALYZE:
        Name: #{feature_name}
        ID: #{feature_id}
        Description: #{feature["description"]}

        #{scope_guidance}

        FILES THAT MAY EXIST (check these first):
        #{files_mentioned.map { |f| "- #{f}" }.join("\n")}

        KEYWORDS TO SEARCH FOR:
        #{keywords.map { |k| "- #{k}" }.join("\n")}

        YOUR TASK:
        1. Use Glob to check if any of the files mentioned above already exist
        2. Use Grep to search for relevant classes, modules, components, or functions
        3. Use Read to examine any existing files that are relevant
        4. Create a summary of what's ALREADY IMPLEMENTED vs what's MISSING

        OUTPUT FORMAT (be concise):

        ## Already Implemented
        - List files that exist with brief description of what they contain
        - Note any partial implementations

        ## Files Requiring Changes (CRITICAL)
        - List EVERY file from the scope that needs modification
        - For each file, note what specific changes are needed
        - Do NOT skip any files from the scope list above

        ## Missing / Needs Implementation
        - List what files or functionality are not yet present
        - Note any gaps in existing implementations

        ## Key Existing Patterns
        - Note any patterns, conventions, or approaches used in existing code that should be followed

        Keep your response under 4000 characters. Be specific about file paths and what exists.
      PROMPT

      logger.detail("  Analyzing existing code for: #{feature_name}")

      # Call Claude Code with explore tools enabled
      analyze_with_claude_code(prompt, workspace_abs)
    rescue StandardError => e
      logger.warn("Failed to analyze existing code for #{feature_name}: #{e.message}")
      "Could not analyze existing code: #{e.message}"
    end

    # Extract keywords from feature for searching
    def extract_keywords(feature)
      keywords = []

      # Add feature name words
      keywords += feature["name"].to_s.split(/\s+/).select { |w| w.length > 3 }

      # Add from description
      keywords += feature["description"].to_s.scan(/\b[A-Z][a-z]+(?:[A-Z][a-z]+)*\b/) # CamelCase words

      # Add from layers
      (feature["layers"] || []).each do |layer|
        desc = layer["description"].to_s
        keywords += desc.scan(/\b[A-Z][a-z]+(?:[A-Z][a-z]+)*\b/)
        keywords += desc.scan(/\b\w+_\w+\b/) # snake_case words
      end

      keywords.uniq.take(15)
    end

    # Extract file paths from layers
    def extract_files_from_layers(layers)
      files = []
      layers.each do |layer|
        files += layer["files"] || []
      end
      files.uniq
    end

    # Call Claude Code CLI with exploration tools
    def analyze_with_claude_code(prompt, workspace)
      cmd = [
        "claude",
        "--model", "sonnet",
        "--print",
        "--dangerously-skip-permissions",
        "--allowedTools", "Read,Glob,Grep",
        "-p", prompt
      ]

      stdout_str = "".dup.force_encoding("UTF-8")
      stderr_str = "".dup.force_encoding("UTF-8")
      timeout = 120

      # Use chdir option instead of Dir.chdir to avoid thread conflicts
      Open3.popen3(*cmd, chdir: workspace) do |stdin, stdout, stderr, wait_thr|
        stdout.set_encoding("UTF-8")
        stderr.set_encoding("UTF-8")
        stdin.close

        start_time = Time.now
        while Time.now - start_time < timeout
          ready = IO.select([stdout, stderr], nil, nil, 1)
          if ready
            ready[0].each do |io|
              begin
                data = io.read_nonblock(8192)
                data = data.force_encoding("UTF-8")
                data = data.encode("UTF-8", invalid: :replace, undef: :replace, replace: "")
                if io == stdout
                  stdout_str << data
                else
                  stderr_str << data
                end
              rescue IO::WaitReadable
                # Continue
              rescue EOFError
                # Stream closed
              end
            end
          end
          break unless wait_thr.alive?
        end

        if wait_thr.alive?
          Process.kill("TERM", wait_thr.pid)
          raise "Analysis timed out"
        end
      end

      stdout_str
    end

    # Generate specs for all features
    # Returns { success: bool, generated: count, failed: count, failed_features: [] }
    # Set parallel_output: true to output prompts for Claude Code parallel Task agents
    def generate_all(features_data, parallel_output: false)
      features = features_data["features"]
      return { success: true, generated: 0, failed: 0, failed_features: [] } if features.empty?

      logger.banner("GENERATING FEATURE SPECS")
      logger.info("Generating detailed specs for #{features.count} features...")

      # Load main spec once (should be reasonable size)
      main_spec = load_main_spec

      # Load context files individually
      context_files = load_context_files

      # Create output directory with absolute path
      specs_dir = File.expand_path(File.join(@config.memory_dir, "feature_specs"))
      FileUtils.mkdir_p(specs_dir)
      logger.info("Specs directory: #{specs_dir}")

      # Find features that need specs generated
      features_needing_specs = features.select do |feature|
        spec_file = File.join(specs_dir, "#{feature["id"]}.md")
        if File.exist?(spec_file)
          content = File.read(spec_file)
          spec_has_errors?(content)  # Regenerate if has errors
        else
          true  # Generate if doesn't exist
        end
      end

      if features_needing_specs.empty?
        logger.ok("All specs already exist and are valid")
        return { success: true, generated: 0, failed: 0, failed_features: [], skipped: features.count }
      end

      # If parallel output mode, output prompts for Claude Code to spawn Task agents
      if parallel_output
        return output_parallel_spec_prompts(features_needing_specs, main_spec, context_files, specs_dir)
      end

      # Otherwise, run spec generation directly with thread parallelism
      results = {}
      semaphore = Mutex.new
      completed_count = 0
      total_count = features_needing_specs.length

      logger.info("Generating #{total_count} specs (6 parallel threads)...")

      # Process in batches - 6 at a time for faster generation
      batch_num = 0
      features_needing_specs.each_slice(6) do |batch|
        batch_num += 1
        batch_names = batch.map { |f| f["name"][0..20] }.join(", ")
        logger.detail("  Batch #{batch_num}: #{batch_names}...")

        threads = batch.map do |feature|
          Thread.new(feature) do |f|
            result = generate_with_retry(f, main_spec, context_files, specs_dir)
            semaphore.synchronize do
              results[f["id"]] = result
              completed_count += 1
              logger.progress("  Progress: #{completed_count}/#{total_count} specs generated")
            end
          end
        end
        threads.each(&:join)

        # Small delay between batches to avoid rate limits
        sleep(1) if features_needing_specs.length > 6
      end

      # Summary
      successful = results.values.count { |r| r[:success] }
      failed_features = results.select { |_, r| !r[:success] }.keys

      logger.ok("Generated #{successful}/#{features.count} feature specs")

      if failed_features.any?
        logger.error("Failed features: #{failed_features.join(', ')}")
      end

      {
        success: failed_features.empty?,
        generated: successful,
        failed: failed_features.count,
        failed_features: failed_features
      }
    end

    # Output prompts for Claude Code to spawn parallel Task agents for spec generation
    # This allows spec generation to be fully parallelized via Claude Code's Task tool
    def output_parallel_spec_prompts(features, main_spec, context_files, specs_dir)
      logger.info("Outputting #{features.count} spec generation prompts for parallel execution...")

      prompts = features.map do |feature|
        # Pre-analyze existing code for each feature (this is fast)
        existing_code_analysis = analyze_existing_code(feature)

        # Extract relevant context
        relevant_context = extract_relevant_context(feature, context_files)

        # Get pattern examples
        layer_types = (feature['layers'] || []).map { |l| l['type'] }.compact.uniq
        pattern_examples = @pattern_extractor.get_examples_for_types(layer_types)

        # Build the full prompt
        prompt = build_prompt(feature, main_spec, relevant_context, existing_code_analysis, pattern_examples)

        {
          feature_id: feature["id"],
          feature_name: feature["name"],
          spec_file: File.join(specs_dir, "#{feature["id"]}.md"),
          prompt: prompt
        }
      end

      # Output JSON for Claude Code to consume
      output = {
        status: 'specs_needed',
        specs_dir: specs_dir,
        total_features: features.count,
        prompts: prompts
      }

      puts ""
      puts "SPEC_GENERATION_OUTPUT:"
      puts JSON.generate(output)
      puts ""
      puts "CLAUDE_ACTION_REQUIRED:"
      puts "Generate feature specs in parallel using Task agents."
      puts ""
      puts "Spawn #{prompts.count} Task agents in a SINGLE message with these settings:"
      prompts.each_with_index do |p, i|
        puts ""
        puts "  Task #{i + 1}:"
        puts "    subagent_type: 'general-purpose'"
        puts "    description: 'Generate spec for #{p[:feature_name]}'"
        puts "    model: 'sonnet'  # Use sonnet for spec generation"
        puts "    prompt: (from prompts[#{i}].prompt in JSON above)"
        puts "    run_in_background: true"
      end
      puts ""
      puts "After all agents complete, save each result to its spec_file path."
      puts "Then re-run the orchestrator to continue."
      puts ""

      { status: :parallel_output, prompts: prompts }
    end

    # Generate spec with retries for a single feature
    def generate_with_retry(feature, main_spec, context_files, specs_dir)
      spec_file = File.join(specs_dir, "#{feature["id"]}.md")
      feature_name = feature["name"]

      # Skip if valid spec already exists
      if File.exist?(spec_file)
        content = File.read(spec_file)
        unless spec_has_errors?(content)
          logger.detail("  ✓ #{feature_name} - using existing valid spec")
          return { success: true, file: spec_file, skipped: true }
        end
        logger.detail("  ⟳ #{feature_name} - regenerating (has errors)")
      end

      # IMPORTANT: Analyze existing code FIRST before generating spec
      # This helps Claude understand what's already implemented
      logger.detail("  → #{feature_name}: Analyzing existing code...")
      existing_code_analysis = analyze_existing_code(feature)
      logger.detail("  → #{feature_name}: Extracting context...")

      MAX_RETRIES.times do |attempt|
        begin
          # Extract relevant context for this feature
          relevant_context = extract_relevant_context(feature, context_files)

          # Get pattern examples for this feature's layer types
          layer_types = (feature['layers'] || []).map { |l| l['type'] }.compact.uniq
          pattern_examples = @pattern_extractor.get_examples_for_types(layer_types)

          # Generate spec with extracted context, existing code analysis, and pattern examples
          spec = generate_feature_spec(feature, main_spec, relevant_context, existing_code_analysis, pattern_examples)

          # Validate the spec doesn't contain error patterns
          if spec_has_errors?(spec)
            logger.warn("Spec for #{feature["name"]} contains errors, retry #{attempt + 1}/#{MAX_RETRIES}")
            sleep(RETRY_DELAY) if attempt < MAX_RETRIES - 1
            next
          end

          # Save to file
          File.write(spec_file, spec)
          logger.detail("Generated spec for: #{feature["name"]}")

          return { success: true, file: spec_file }
        rescue StandardError => e
          logger.warn("Attempt #{attempt + 1}/#{MAX_RETRIES} failed for #{feature["name"]}: #{e.message}")
          sleep(RETRY_DELAY) if attempt < MAX_RETRIES - 1
        end
      end

      # All retries failed
      logger.error("Failed to generate spec for #{feature["name"]} after #{MAX_RETRIES} attempts")
      { success: false, error: "Max retries exceeded" }
    end

    # Check if spec content contains error patterns
    def spec_has_errors?(content)
      return true if content.nil? || content.strip.empty?
      return true if content.length < 500 # Too short to be valid

      ERROR_PATTERNS.any? { |pattern| content.match?(pattern) }
    end

    # Validate all existing specs in a directory
    def validate_specs(specs_dir, feature_ids)
      missing = []
      invalid = []

      feature_ids.each do |fid|
        spec_file = File.join(specs_dir, "#{fid}.md")

        if !File.exist?(spec_file)
          missing << fid
        else
          content = File.read(spec_file)
          if spec_has_errors?(content)
            invalid << fid
          end
        end
      end

      { missing: missing, invalid: invalid, valid: missing.empty? && invalid.empty? }
    end

    private

    def load_main_spec
      spec_file = File.join(@config.memory_dir, "spec.md")
      return "" unless File.exist?(spec_file)

      content = File.read(spec_file)
      # Truncate if too large
      content.length > 50_000 ? content[0...50_000] + "\n\n[Truncated...]" : content
    end

    def load_context_files
      context_dir = @config.context_dir
      return {} unless File.directory?(context_dir)

      files = {}
      Dir.glob(File.join(context_dir, "*")).each do |file|
        next unless File.file?(file)
        next if File.basename(file) == "README.md"
        next if file.include?("_processed")

        name = File.basename(file)
        content = File.read(file, encoding: "UTF-8")
        content = content.encode("UTF-8", invalid: :replace, undef: :replace, replace: "")
        files[name] = content
      end
      files
    end

    def extract_relevant_context(feature, context_files)
      extractions = []

      context_files.each do |filename, content|
        next if content.strip.empty?

        if content.length <= MAX_CHUNK_SIZE
          extraction = extract_from_content(feature, filename, content)
          extractions << extraction if extraction && !extraction.strip.empty?
        else
          chunks = chunk_content(content, MAX_CHUNK_SIZE)
          logger.detail("  Chunking #{filename} into #{chunks.length} parts for #{feature["name"]}")

          chunks.each_with_index do |chunk, idx|
            extraction = extract_from_content(feature, "#{filename} (part #{idx + 1})", chunk)
            extractions << extraction if extraction && !extraction.strip.empty?
          end
        end
      end

      safe_extractions = extractions.map { |e| e.to_s.encode("UTF-8", invalid: :replace, undef: :replace, replace: "") }
      combined = safe_extractions.join("\n\n---\n\n")

      if combined.length > MAX_CONTEXT_PER_FEATURE
        combined = combined[0...MAX_CONTEXT_PER_FEATURE] + "\n\n[Context truncated for length...]"
      end

      combined
    end

    def extract_from_content(feature, source_name, content)
      prompt = <<~PROMPT
        You are extracting relevant information from documentation for a specific feature.

        ## FEATURE
        Name: #{feature["name"]}
        Description: #{feature["description"]}

        Tasks:
        #{(feature["layers"] || []).map { |t| "- #{t.is_a?(Hash) ? t["description"] : t}" }.join("\n")}

        ## SOURCE DOCUMENT: #{source_name}
        #{content}

        ## YOUR TASK
        Extract ONLY the parts of this document that are directly relevant to implementing the feature above.

        For GraphQL schemas: Extract only types, queries, mutations that this feature needs.
        For specifications: Extract only sections about this feature's domain.
        For guides: Extract only patterns/examples relevant to this feature.

        If nothing is relevant, respond with just: "NO_RELEVANT_CONTENT"

        Otherwise, output the relevant excerpts with brief labels. Be selective - only include what's needed.
        Keep your response under 15000 characters.
      PROMPT

      response = @claude.call(prompt, timeout: 120, model: "sonnet")
      response = response.to_s.encode("UTF-8", invalid: :replace, undef: :replace, replace: "")

      return nil if response.strip == "NO_RELEVANT_CONTENT"
      return nil if spec_has_errors?(response)

      "### From #{source_name}\n#{response}"
    rescue StandardError => e
      logger.warn("Failed to extract from #{source_name} for #{feature["name"]}: #{e.message}")
      nil
    end

    def chunk_content(content, max_size)
      if content.include?("type ") && content.include?("{")
        chunk_graphql(content, max_size)
      else
        chunk_by_sections(content, max_size)
      end
    end

    def chunk_graphql(content, max_size)
      chunks = []
      current_chunk = ""

      definitions = content.scan(/((?:type|input|enum|interface|union|scalar)\s+\w+[^}]*\})/m).flatten

      return chunk_by_sections(content, max_size) if definitions.empty?

      definitions.each do |defn|
        if (current_chunk.length + defn.length) > max_size
          chunks << current_chunk unless current_chunk.empty?
          current_chunk = defn
        else
          current_chunk += "\n\n" + defn
        end
      end

      chunks << current_chunk unless current_chunk.empty?
      chunks
    end

    def chunk_by_sections(content, max_size)
      chunks = []
      current_chunk = ""

      sections = content.split(/\n\n+|(?=^#+\s)/m)

      sections.each do |section|
        if section.length > max_size
          lines = section.lines
          lines.each do |line|
            if (current_chunk.length + line.length) > max_size
              chunks << current_chunk unless current_chunk.empty?
              current_chunk = line
            else
              current_chunk += line
            end
          end
        elsif (current_chunk.length + section.length) > max_size
          chunks << current_chunk unless current_chunk.empty?
          current_chunk = section
        else
          current_chunk += "\n\n" + section
        end
      end

      chunks << current_chunk unless current_chunk.empty?
      chunks
    end

    def generate_feature_spec(feature, main_spec, relevant_context, existing_code_analysis = nil, pattern_examples = nil)
      prompt = build_prompt(feature, main_spec, relevant_context, existing_code_analysis, pattern_examples)
      @claude.call(prompt, timeout: 180)  # Uses default opus model
    end

    def build_prompt(feature, main_spec, relevant_context, existing_code_analysis = nil, pattern_examples = nil)
      existing_code_section = if existing_code_analysis && !existing_code_analysis.strip.empty?
                                <<~EXISTING
                                  ## EXISTING CODE ANALYSIS (CRITICAL - READ THIS FIRST)
                                  The following analysis shows what's already implemented in the codebase.
                                  DO NOT plan to recreate files or functionality that already exists!

                                  #{existing_code_analysis[0..15000]}

                                EXISTING
                              else
                                ""
                              end

      golden_examples_section = build_golden_examples_section(pattern_examples)

      <<~PROMPT
        Create a CONCISE implementation guide for this feature. This is a planning document, NOT code generation.

        #{existing_code_section}
        #{golden_examples_section}

        ## FEATURE
        Name: #{feature["name"]}
        ID: #{feature["id"]}
        Description: #{feature["description"]}
        Dependencies: #{(feature["depends_on"] || []).join(", ").then { |s| s.empty? ? "None" : s }}

        Tasks:
        #{format_layers(feature["layers"])}

        ## CONTEXT
        #{relevant_context[0..30000]}

        ## OUTPUT FORMAT (Keep each section brief - aim for ~2000 words total)

        ### 1. Overview (2-3 sentences)
        What this feature does and why it matters.

        ### 2. Already Implemented (IMPORTANT)
        - List files/functionality that ALREADY EXIST based on the existing code analysis above
        - Note what can be reused or extended

        ### 3. Data Model (bullet points only)
        - ONLY list tables/columns that need to be CREATED or MODIFIED
        - Skip if no database changes needed
        - NO migration code, just the schema outline

        ### 4. Files to Create or Modify (list format)
        For each file, ONE line with:
        - Path | CREATE or MODIFY | Purpose | Key methods
        Example: `app/models/user.rb | MODIFY | Add authentication | devise modules`

        IMPORTANT: Mark existing files as MODIFY, not CREATE

        ### 5. Key Implementation Notes (bullet points)
        - Important patterns to follow from existing code
        - Which Pylon API calls to use (just names, not full queries)
        - Validation rules
        - Edge cases to handle

        ### 6. Success Criteria (checklist)
        - [ ] Criterion 1
        - [ ] Criterion 2

        ### 7. Testing Plan
        Specify tests needed to verify this feature works correctly.

        **Backend Tests (RSpec):**
        - List model specs needed (e.g., `spec/models/user_spec.rb`)
        - List service/interaction specs needed
        - List GraphQL query/mutation specs needed
        - What scenarios to test (happy path, edge cases, errors)

        **Frontend Tests (Vitest/React Testing Library):**
        - List component tests needed (e.g., `__tests__/ComponentName.test.tsx`)
        - What user interactions to test
        - What states to verify (loading, error, success)

        **E2E Tests (Playwright):**
        - List user flows to test end-to-end
        - Critical paths that must work
        - Example: "User can upload document and see it in the list"

        Be specific about file paths and test scenarios. The QA layer will use this to write and run tests.

        CRITICAL RULES:
        - DO NOT plan to create files that already exist - MODIFY them instead
        - Reference existing patterns from the codebase
        - DO NOT include full code implementations
        - DO NOT include complete GraphQL queries/mutations
        - Keep it under 2500 words
        - Use bullet points and lists, not paragraphs
        - The code generator will write the actual code - this is just the roadmap
      PROMPT
    end

    def format_layers(layers)
      return "No layers defined" if layers.nil? || layers.empty?

      # Handle layers as an array of layer objects
      if layers.is_a?(Array)
        # Group by type for better organization
        grouped = layers.group_by { |l| l["type"] || "other" }
        grouped.map do |type, type_layers|
          layer_name = case type
                       when "database", "model" then "Database & Models"
                       when "graphql_type", "graphql_query" then "GraphQL Types & Queries"
                       when "graphql_mutation" then "GraphQL Mutations"
                       when "component", "hook" then "React Components"
                       when "controller", "service" then "Backend Services"
                       when "integration" then "Integration & Polish"
                       else type.to_s.capitalize
                       end
          tasks_list = type_layers.map { |l| l["description"] || l.to_s }
          "#{layer_name}:\n#{tasks_list.map { |t| "  - #{t}" }.join("\n")}"
        end.join("\n\n")
      else
        # Fallback for Hash format (layer_num => tasks)
        layers.map do |layer_num, tasks|
          layer_name = case layer_num.to_i
                       when 0 then "Database & Models"
                       when 1 then "GraphQL Types & Queries"
                       when 2 then "GraphQL Mutations"
                       when 3 then "React Components"
                       when 4 then "Integration & Polish"
                       when 5 then "QA & Testing"
                       else "Layer #{layer_num}"
                       end

          tasks_list = if tasks.is_a?(Array)
                         tasks.map { |t| t.is_a?(Hash) ? t["description"] : t }
                       else
                         [tasks.to_s]
                       end

          "#{layer_name}:\n#{tasks_list.map { |t| "  - #{t}" }.join("\n")}"
        end.join("\n\n")
      end
    end

    # Build the golden examples section from pattern examples
    def build_golden_examples_section(pattern_examples)
      return "" if pattern_examples.nil? || pattern_examples.empty?

      sections = []
      sections << "## GOLDEN EXAMPLES (MUST FOLLOW THESE PATTERNS)"
      sections << ""
      sections << "The following code examples are from the existing codebase. Your implementation MUST follow these patterns exactly."
      sections << ""

      pattern_examples.each do |pattern_type, data|
        source_label = data[:source] == 'reference' ? ' (from reference codebase)' : ''
        sections << "### #{pattern_type.to_s.gsub('_', ' ').split.map(&:capitalize).join(' ')}#{source_label}"
        sections << ""
        sections << "**Description**: #{data[:description]}" if data[:description]
        sections << ""

        if data[:example]
          # Determine language for syntax highlighting
          lang = case pattern_type.to_s
                 when /react|component|hook|tsx|jsx/ then 'tsx'
                 when /vitest|jest|test/ then 'typescript'
                 else 'ruby'
                 end

          # Truncate very long examples
          example = data[:example].to_s
          example = example[0..2000] + "\n# ... truncated ..." if example.length > 2000

          sections << "```#{lang}"
          sections << example.strip
          sections << "```"
          sections << ""
        end
      end

      sections.join("\n")
    end
  end
end
