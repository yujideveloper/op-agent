# frozen_string_literal: true

require "securerandom"

module OpAgent
  # Writes secret output to a file without following symbolic links and
  # without leaving a partial file behind.
  #
  # The data goes to a private temporary file in the target directory,
  # which is then linked into place (new files) or renamed over the target
  # (an existing regular file, with --force or after +confirm+ agreed). A
  # new file gets +mode+; an existing file keeps its permissions, like the
  # official CLI.
  #
  # +confirm+ is called with the path when the file exists and +force+ is
  # not set. It returns true to overwrite, false to keep the file, or nil
  # when nobody can be asked.
  module SecureFileWriter
    DEFAULT_MODE = 0o600
    LINK_UNSUPPORTED = [Errno::EPERM, Errno::EOPNOTSUPP, Errno::EXDEV, Errno::ENOSYS].freeze

    # Raised when the user chose to keep an existing file.
    class Declined < Error; end

    module_function

    def write(path, data, mode: DEFAULT_MODE, force: false, confirm: nil)
      path = File.expand_path(path)
      existing = existing_stat(path)
      confirm_overwrite!(path, confirm) if existing && !force

      temp = temp_path(path)
      write_temp(temp, data, existing ? existing.mode & 0o7777 : mode)
      existing ? File.rename(temp, path) : link_new(temp, path, data, mode)
      path
    rescue SystemCallError => e
      raise UsageError, "cannot write #{path}: #{e.message}"
    ensure
      begin
        File.unlink(temp) if temp
      rescue Errno::ENOENT
        nil
      end
    end

    def confirm_overwrite!(path, confirm)
      answer = confirm&.call(path)
      if answer.nil?
        raise Error, "#{path} already exists; cannot prompt for confirmation, use the '-f' or '--force' flag " \
                     "to skip confirmation"
      end
      raise Declined, "#{path} was kept" unless answer
    end

    def parse_mode(value)
      raise UsageError, "invalid file mode: #{value}" unless value.match?(/\A0?[0-7]{3}\z/)

      value.to_i(8)
    end

    def existing_stat(path)
      stat = File.lstat(path)
      raise UsageError, "#{path} is not a regular file" if stat.symlink? || !stat.file?

      stat
    rescue Errno::ENOENT
      nil
    end

    def temp_path(path)
      File.join(File.dirname(path), ".#{File.basename(path)}.#{SecureRandom.hex(6)}.tmp")
    end

    def write_temp(temp, data, mode)
      File.open(temp, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |file|
        file.binmode
        file.write(data)
        file.flush
        file.fsync
        file.chmod(mode)
      end
    end

    # Links the finished file into place; fails if the target appeared in
    # the meantime. Falls back to an exclusive create on file systems
    # without hard links.
    def link_new(temp, path, data, mode)
      File.link(temp, path)
    rescue Errno::EEXIST
      raise UsageError, "#{path} already exists; pass --force to overwrite it"
    rescue *LINK_UNSUPPORTED
      write_exclusive(path, data, mode)
    end

    def write_exclusive(path, data, mode)
      file = File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) # rubocop:disable Style/FileOpen
      begin
        file.binmode
        file.write(data)
        file.fsync
        file.chmod(mode)
      rescue StandardError
        # The file is ours (created with EXCL), so it is safe to remove.
        File.unlink(path)
        raise
      ensure
        file.close
      end
    rescue Errno::EEXIST
      raise UsageError, "#{path} already exists; pass --force to overwrite it"
    end
  end
end
