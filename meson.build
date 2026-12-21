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

foreach t : ['lumen-power']
  configure_file(input: 'src' / t + '.py.in', output: t, configuration: conf,
                 install_dir: get_option('bindir'), install_mode: 'rwxr-xr-x')
endforeach

if get_option('nls')
  subdir('po')
endif
