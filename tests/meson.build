test_script = find_program('run-test.sh', required: false)
if test_script.found()
    test('launcher', test_script, args: [meson.project_build_root() / 'src' / 'orbylis-agent'])
endif

ask_script = find_program('run-ask-test.sh', required: false)
if ask_script.found()
    test('ask', ask_script, args: [meson.project_build_root() / 'src' / 'orbylis-agent'])
endif

chat_script = find_program('run-chat-test.sh', required: false)
if chat_script.found()
    test('chat', chat_script, args: [meson.project_build_root() / 'src' / 'orbylis-agent'])
endif

skills_script = find_program('run-skills-test.sh', required: false)
if skills_script.found()
    test('skills', skills_script, args: [meson.project_build_root() / 'src' / 'orbylis-agent'])
endif
