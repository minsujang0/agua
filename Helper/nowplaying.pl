# AppBar 지금 재생 도우미: Apple 서명 perl이 라이브러리를 불러 MediaRemote를 대신 읽는다.
use strict; use DynaLoader;
my $lib = DynaLoader::dl_load_file($ARGV[0], 0) or die "load: " . DynaLoader::dl_error();
my $sym = DynaLoader::dl_find_symbol($lib, "appbar_nowplaying_run") or die "symbol";
my $sub = DynaLoader::dl_install_xsub("main::run", $sym);
&$sub();
