# frozen_string_literal: true

module OpAgent
  # The persistent marker of an explicit lock.
  #
  # An empty 0600 file named "locked" in the runtime directory. It holds
  # no data; its presence alone keeps the agent locked across restarts.
  # Anything other than a private, empty regular file is treated as
  # invalid so that callers can refuse to operate.
  class LockMarker
    FILE_NAME = "locked"

    attr_reader :path

    def initialize(dir)
      @dir = dir
      @path = File.join(dir, FILE_NAME)
    end

    # Returns :locked or :unlocked. Raises InsecurePathError when the
    # marker exists but cannot be trusted.
    def state
      stat = File.lstat(path)
    rescue Errno::ENOENT
      :unlocked
    rescue SystemCallError => e
      raise InsecurePathError, "cannot inspect lock marker #{path}: #{e.message}"
    else
      SecureFS.verify_private_file!(path, stat)
      raise InsecurePathError, "lock marker #{path} is not empty" unless stat.zero?

      :locked
    end

    def locked?
      state == :locked
    end

    def create!
      File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600, &:fsync)
      sync_dir
      verify!(:locked)
    rescue Errno::EEXIST
      verify!(:locked)
    end

    def remove!
      begin
        File.unlink(path)
      rescue Errno::ENOENT
        # Already removed.
      end
      sync_dir
      verify!(:unlocked)
    end

    private

    def verify!(expected)
      actual = state
      return if actual == expected

      raise InsecurePathError, "lock marker #{path} is #{actual}, expected #{expected}"
    end

    def sync_dir
      File.open(@dir, File::RDONLY, &:fsync)
    rescue SystemCallError
      # Some file systems do not support fsync on directories.
      nil
    end
  end
end
