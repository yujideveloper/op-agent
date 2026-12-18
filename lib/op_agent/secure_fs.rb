# frozen_string_literal: true

require "fileutils"

module OpAgent
  # Checks for the private files and directories that op-agent creates.
  #
  # Every check uses lstat so that a symbolic link is never followed in
  # place of the expected file.
  module SecureFS
    module_function

    # Creates +path+ (and missing parents) and verifies that +path+ is a
    # directory owned by the current user and inaccessible to others.
    def ensure_private_dir(path)
      parent = File.dirname(path)
      FileUtils.mkdir_p(parent, mode: 0o700)
      verify_trusted_parent!(parent)
      begin
        Dir.mkdir(path, 0o700)
      rescue Errno::EEXIST
        # Verified below.
      end
      verify_private_dir!(path)
      path
    end

    def verify_private_dir!(path)
      stat = lstat!(path)
      raise InsecurePathError, "#{path} is a symbolic link" if stat.symlink?
      raise InsecurePathError, "#{path} is not a directory" unless stat.directory?

      verify_owner!(path, stat)
      return if stat.mode.nobits?(0o077)

      raise InsecurePathError, format("%<path>s must not be accessible by other users (mode %<mode>04o)",
                                      path: path, mode: stat.mode & 0o7777)
    end

    # A parent directory may be a symbolic link (for example a home
    # directory on another volume), but it must not be writable by other
    # users unless the sticky bit prevents them from replacing entries.
    def verify_trusted_parent!(path)
      stat = File.stat(path)
      raise InsecurePathError, "#{path} is not a directory" unless stat.directory?
      raise InsecurePathError, "#{path} is owned by another user" unless [Process.uid, 0].include?(stat.uid)
      return if stat.mode.nobits?(0o022) || stat.sticky?

      raise InsecurePathError, "#{path} is writable by other users"
    rescue Errno::ENOENT, Errno::EACCES => e
      raise InsecurePathError, "#{path}: #{e.message}"
    end

    def verify_private_file!(path, stat)
      raise InsecurePathError, "#{path} is a symbolic link" if stat.symlink?
      raise InsecurePathError, "#{path} is not a regular file" unless stat.file?

      verify_owner!(path, stat)
      return if stat.mode.nobits?(0o077)

      raise InsecurePathError, "#{path} must not be accessible by other users"
    end

    def verify_owner!(path, stat)
      return if stat.uid == Process.uid

      raise InsecurePathError, "#{path} is owned by another user (uid #{stat.uid})"
    end

    def lstat!(path)
      File.lstat(path)
    rescue SystemCallError => e
      raise InsecurePathError, "#{path}: #{e.message}"
    end
  end
end
