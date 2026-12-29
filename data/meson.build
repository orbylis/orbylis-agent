install_data('agents.json', install_dir: datadir / 'orbylis-agent')
install_data('org.orbylis.agent.gschema.xml', install_dir: datadir / 'glib-2.0' / 'schemas')
install_data('org.orbylis.agent.desktop.in', install_dir: datadir / 'applications', rename: 'org.orbylis.agent.desktop')
gnome.post_install(glib_compile_schemas: true)
install_data('org.orbylis.agent.url.desktop.in', install_dir: datadir / 'applications', rename: 'org.orbylis.agent.url.desktop')
install_data('task-tools.json', install_dir: datadir / 'orbylis-agent')
configure_file(
    input: 'org.orbylis.AgentTasks.service.in',
    output: 'org.orbylis.AgentTasks.service',
    configuration: {'bindir': prefix / get_option('bindir')},
    install_dir: datadir / 'dbus-1' / 'services'
)
