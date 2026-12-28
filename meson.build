project('lumen-power', version: '3.7', license: 'GPL-2.0-or-later', meson_version: '>= 0.62')

# Every part of Lumen installs into the same places: programs in bindir,
# Python modules in share/lumen-wm. That is the contract between repositories.
prefix = get_option('prefix')
bindir = prefix / get_option('bindir')
datadir = get_option('datadir')
pkgdatadir = datadir / 'lumen-wm'

conf = configuration_data()
conf.set('domain', meson.project_name())
conf.set('localedir', prefix / get_option('localedir'))
conf.set('themedir', prefix / datadir / 'themes')
conf.set('pkgdatadir', prefix / pkgdatadir)
conf.set('bindir', bindir)
conf.set('sysconfdir', prefix / get_option('sysconfdir'))
conf.set('libexecdir', prefix / get_option('libexecdir'))

foreach t : ['lumen-power']
  configure_file(input: 'src' / t + '.py.in', output: t, configuration: conf,
                 install_dir: get_option('bindir'), install_mode: 'rwxr-xr-x')
endforeach

foreach m : ['lumen_power_x11', 'lumen_power_wayland', 'lumen_swaylock', 'lumen_power_ask']
  configure_file(input: 'src' / m + '.py.in', output: m + '.py',
                 configuration: conf, install_dir: pkgdatadir)
endforeach

# what lumen-power needs in a Wayland session; X11 ones don't use it
fs = import('fs')
wayland_client = dependency('wayland-client', required: get_option('wayland'))
wayland_protocols = dependency('wayland-protocols', version: '>= 1.27', required: get_option('wayland'))
wayland_scanner = dependency('wayland-scanner', native: true, required: get_option('wayland'))
use_wayland = add_languages('c', native: false, required: get_option('wayland')) and wayland_client.found() and wayland_protocols.found() and wayland_scanner.found()
if use_wayland
  scanner = find_program(wayland_scanner.get_variable('wayland_scanner'))
  protocol_dir = wayland_protocols.get_variable('pkgdatadir')
  sources = []
  foreach p : [
      protocol_dir / 'staging/ext-idle-notify/ext-idle-notify-v1.xml',
      # the layer shell's popups are of it
      protocol_dir / 'stable/xdg-shell/xdg-shell.xml',
      # not in wayland-protocols; vendored from wlr-protocols
      'protocols/wlr-layer-shell-unstable-v1.xml',
      'protocols/wlr-output-power-management-unstable-v1.xml',
    ]
    foreach kind : [['client-header', '.h'], ['private-code', '.c']]
      sources += custom_target(fs.stem(p) + '-client-protocol' + kind[1],
        input: p, output: '@BASENAME@-client-protocol' + kind[1],
        command: [scanner, kind[0], '@INPUT@', '@OUTPUT@'])
    endforeach
  endforeach
  executable('lumen-idle', 'src/lumen-idle.c', sources,
             c_args: ['-std=gnu99'], dependencies: wayland_client,
             install: true, install_dir: get_option('libexecdir'))
endif
summary({'Wayland': use_wayland})

if get_option('nls')
  subdir('po')
endif
