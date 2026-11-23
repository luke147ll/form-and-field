module TakeoffTool

  # Folder for files the user creates (learned rules, saved templates, crash
  # backups). These used to be written inside the extension's install folder,
  # which is replaced on every update and can be read-only.
  #
  #   Windows: %APPDATA%/FormAndField
  #   macOS:   ~/Library/Application Support/FormAndField
  #
  # Falls back to the old location (PLUGIN_DIR/data) if the folder cannot be
  # created, so the extension keeps working either way.
  def self.user_data_dir
    return @user_data_dir if @user_data_dir
    legacy = File.join(PLUGIN_DIR, 'data')
    base = if ENV['APPDATA'] && !ENV['APPDATA'].empty?
             ENV['APPDATA'].tr('\\', '/')
           elsif RUBY_PLATFORM =~ /darwin/i
             File.join(Dir.home, 'Library', 'Application Support')
           else
             File.join(Dir.home, '.config')
           end
    dir = File.join(base, 'FormAndField')
    begin
      require 'fileutils'
      FileUtils.mkdir_p(dir)
      probe = File.join(dir, '.write_test')
      File.write(probe, '')
      File.delete(probe)
      @user_data_dir = dir
    rescue => e
      puts "[FF] User data folder unavailable (#{e.message}); using #{legacy}"
      @user_data_dir = legacy
    end
    @user_data_dir
  end

  # Path of a user data file. The first time it is asked for, the copy that
  # shipped with (or was previously saved into) the install folder is carried
  # over, so existing rules and templates are not lost by the move.
  def self.user_data_file(name)
    path = File.join(user_data_dir, name)
    shipped = File.join(PLUGIN_DIR, 'data', name)
    if !File.exist?(path) && File.exist?(shipped) && File.expand_path(path) != File.expand_path(shipped)
      begin
        require 'fileutils'
        FileUtils.cp(shipped, path)
      rescue => e
        puts "[FF] Could not copy #{name} to user data folder: #{e.message}"
        return shipped
      end
    end
    path
  end

  # Like user_data_file, for a folder of files. Each shipped file is copied
  # once; the names already carried over are remembered, so a template the
  # user deletes is not resurrected, while templates added by a later
  # version of the extension still appear.
  def self.user_data_subdir(name)
    dir = File.join(user_data_dir, name)
    shipped = File.join(PLUGIN_DIR, 'data', name)
    return shipped if File.expand_path(dir) == File.expand_path(shipped)
    begin
      require 'fileutils'
      require 'json'
      FileUtils.mkdir_p(dir)
      marker = File.join(dir, '.seeded.json')
      seeded = File.exist?(marker) ? (JSON.parse(File.read(marker)) rescue []) : []
      changed = false
      Dir.glob(File.join(shipped, '*')).each do |src|
        next unless File.file?(src)
        base = File.basename(src)
        next if seeded.include?(base)
        dest = File.join(dir, base)
        FileUtils.cp(src, dest) unless File.exist?(dest)
        seeded << base
        changed = true
      end
      File.write(marker, JSON.generate(seeded)) if changed
      dir
    rescue => e
      puts "[FF] Could not prepare #{name} in user data folder: #{e.message}"
      shipped
    end
  end

end
