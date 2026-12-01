Pod::Spec.new do |s|
  s.name             = 'owlsonic_rs'
  s.version          = '0.1.0'
  s.summary          = 'OwlSonic native Rust SIMD, MP4 remux, lofty tags, and DSP library.'
  s.description      = 'Prebuilt/compiled Rust C-ABI shared library bundled into OwlSonic.app.'
  s.homepage         = 'https://owlsonic.local'
  s.license          = { :type => 'MIT' }
  s.author           = { 'OwlSonic' => 'dev@owlsonic.local' }
  s.source           = { :path => '.' }
  s.platform         = :osx, '12.0'

  s.prepare_command = <<-CMD
    set -e
    mkdir -p Libraries
    CARGO_BIN="${HOME}/.cargo/bin/cargo"
    if [ ! -x "$CARGO_BIN" ]; then
      CARGO_BIN="$(command -v cargo || true)"
    fi
    if [ -n "$CARGO_BIN" ] && [ -x "$CARGO_BIN" ]; then
      "$CARGO_BIN" build --release --manifest-path ../Cargo.toml
      cp ../target/release/libowlsonic_rs.dylib Libraries/libowlsonic_rs.dylib
      install_name_tool -id "@rpath/libowlsonic_rs.dylib" Libraries/libowlsonic_rs.dylib
    fi
  CMD

  s.vendored_libraries = 'Libraries/libowlsonic_rs.dylib'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
end
