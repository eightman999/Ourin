target = ENV.fetch('OURIN_MRUBY_TARGET', 'host')
builder = target == 'host' ? MRuby::Build : MRuby::CrossBuild
builder.new(target) do |conf|
  conf.toolchain :clang
  unless target == 'host'
    [conf.cc, conf.cxx, conf.linker].each { |tool| tool.flags << "-arch #{target}" }
  end
  conf.gembox 'default'
  conf.cc.flags << '-mmacosx-version-min=13.0'
  conf.cc.defines << 'MRB_UTF8_STRING'
end
