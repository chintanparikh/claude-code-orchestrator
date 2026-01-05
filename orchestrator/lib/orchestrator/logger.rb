# frozen_string_literal: true

module Orchestrator
  class Logger
    attr_reader :pastel, :log_file

    def initialize(log_file: nil)
      @pastel = Pastel.new
      @log_file = log_file || File.join(Orchestrator.config.logs_dir, "orchestrator.log")
      FileUtils.mkdir_p(File.dirname(@log_file))
    end

    def info(message)
      log(:info, message, pastel.blue(format_message(message)))
    end

    def ok(message)
      log(:ok, message, pastel.green("#{format_message(message)} ✓"))
    end

    def warn(message)
      log(:warn, message, pastel.yellow("#{format_message(message)} ⚠"))
    end

    def error(message)
      log(:error, message, pastel.red("#{format_message(message)} ✗"))
    end

    def task(message)
      log(:task, message, pastel.cyan("#{format_message(message)} →"))
    end

    def test(message)
      log(:test, message, pastel.magenta("#{format_message(message)} 🧪"))
    end

    def feature(message)
      log(:feature, message, pastel.white.bold("#{format_message(message)} 📦"))
    end

    def layer(message)
      log(:layer, message, pastel.cyan("#{format_message(message)} ⚡"))
    end

    def detail(message)
      log(:detail, message, pastel.blue("    #{message}"))
    end

    def file(message)
      log(:file, message, pastel.green("    📄 #{message}"))
    end

    def cmd(message)
      log(:cmd, message, pastel.yellow("    💻 #{message}"))
    end

    def claude(message)
      log(:claude, message, pastel.magenta("    🤖 #{message}"))
    end

    def progress(message)
      log(:progress, message, pastel.white(format_message(message)))
    end

    def banner(title)
      puts
      puts pastel.cyan("╔#{"═" * 60}╗")
      puts pastel.cyan("║  #{title.ljust(56)}  ║")
      puts pastel.cyan("╚#{"═" * 60}╝")
      puts
    end

    def separator
      puts pastel.dim("─" * 62)
    end

    private

    def format_message(message)
      "[#{timestamp}] #{message}"
    end

    def timestamp
      Time.now.strftime("%H:%M:%S")
    end

    def log(level, raw_message, formatted_message)
      puts formatted_message
      File.open(@log_file, "a") { |f| f.puts "[#{timestamp}] [#{level.upcase}] #{raw_message}" }
    end
  end
end
