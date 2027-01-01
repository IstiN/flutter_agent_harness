import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('faPerProcessBootEnvVars', () {
    test('is exactly the v1 core tier: the trace sink', () {
      // gh-2891 v1 core: only the per-process trace/log sink is scrubed by
      // default. Provider bindings are an explicit opt-in tier and
      // FAH_JOB_LOG_DIR is not a per-process boot var of bin/fah_runapp.dart.
      expect(faPerProcessBootEnvVars, {'FA_LOG_FILE'});
    });

    test('does not contain the provider boot tier', () {
      for (final name in faProviderBootEnvVars) {
        expect(faPerProcessBootEnvVars, isNot(contains(name)));
      }
    });

    test('provider opt-in tier names every FA_PROVIDER_* binding', () {
      expect(faProviderBootEnvVars, {
        'FA_PROVIDER_TYPE',
        'FA_PROVIDER_NAME',
        'FA_PROVIDER_CONFIG',
        'FA_PROVIDER_CONFIG_BASE64',
        'FA_PROVIDERS_QUEUE',
      });
    });
  });

  group('FaBootEnvScrubber.scrub', () {
    test('removes FA_LOG_FILE and keeps session-correlation vars', () {
      const scrubber = FaBootEnvScrubber();
      final env = {
        'FA_LOG_FILE': '/workspace/.dmtools/fa-trace.log',
        sessionIdEnvVar: 'sess-1',
        providerEnvVar: 'openai-completions',
        modelEnvVar: 'gpt-x',
        'PATH': '/usr/bin:/bin',
        'HOME': '/home/ci',
      };

      final scrubed = scrubber.scrub(env);

      expect(
        scrubed.containsKey('FA_LOG_FILE'),
        isFalse,
        reason:
            'key REMOVAL, never an empty-string pin (gh-2891 platform '
            'fact 3: getenv must behave like a clean shell)',
      );
      expect(scrubed[sessionIdEnvVar], 'sess-1');
      expect(scrubed[providerEnvVar], 'openai-completions');
      expect(scrubed[modelEnvVar], 'gpt-x');
      expect(scrubed['PATH'], '/usr/bin:/bin');
      expect(scrubed['HOME'], '/home/ci');
    });

    test('does not mutate the input map', () {
      const scrubber = FaBootEnvScrubber();
      final env = {'FA_LOG_FILE': '/parent/trace.log', 'A': '1'};

      scrubber.scrub(env);

      expect(env['FA_LOG_FILE'], '/parent/trace.log');
      expect(env['A'], '1');
    });

    test('removes blank-pinned entries too (blank reads as unset)', () {
      const scrubber = FaBootEnvScrubber();
      final scrubed = scrubber.scrub({
        'FA_LOG_FILE': '',
        'FA_PROVIDER_TYPE': '',
      });

      expect(scrubed.containsKey('FA_LOG_FILE'), isFalse);
      expect(
        scrubed.containsKey('FA_PROVIDER_TYPE'),
        isTrue,
        reason: 'outside the core tier',
      );
    });

    test('does not touch non-boot FA_ vars', () {
      const scrubber = FaBootEnvScrubber();
      final scrubed = scrubber.scrub({
        'FA_BIN': '/usr/local/bin/fa',
        'FA_TOOLS': 'bash,read',
        'FA_LOG_FILE': '/parent/trace.log',
      });

      expect(scrubed['FA_BIN'], '/usr/local/bin/fa');
      expect(scrubed['FA_TOOLS'], 'bash,read');
      expect(scrubed.containsKey('FA_LOG_FILE'), isFalse);
    });

    test('provider tier joins the scrub only when explicitly requested', () {
      final optIn = const FaBootEnvScrubber().withVars({
        ...faPerProcessBootEnvVars,
        ...faProviderBootEnvVars,
      });
      final scrubed = optIn.scrub({
        'FA_LOG_FILE': '/parent/trace.log',
        'FA_PROVIDER_TYPE': 'openai-completions',
        'FA_PROVIDERS_QUEUE': 'main',
        'FAH_PROVIDER': 'mock',
      });

      expect(scrubed.containsKey('FA_LOG_FILE'), isFalse);
      expect(scrubed.containsKey('FA_PROVIDER_TYPE'), isFalse);
      expect(scrubed.containsKey('FA_PROVIDERS_QUEUE'), isFalse);
      expect(
        scrubed['FAH_PROVIDER'],
        'mock',
        reason: 'FAH_PROVIDER is session correlation, not a boot binding',
      );
    });

    test('POSIX default is case-sensitive (fa_log_file survives)', () {
      const scrubber = FaBootEnvScrubber();
      final scrubed = scrubber.scrub({'fa_log_file': '/parent/trace.log'});

      expect(scrubed['fa_log_file'], '/parent/trace.log');
    });

    test('caseInsensitive mode removes every casing variant', () {
      const scrubber = FaBootEnvScrubber(caseInsensitive: true);
      final scrubed = scrubber.scrub({
        'fa_log_file': '/a.log',
        'Fa_Log_File': '/b.log',
        'FA_LOG_FILE': '/c.log',
        'KEEP': '1',
      });

      expect(scrubed.containsKey('fa_log_file'), isFalse);
      expect(scrubed.containsKey('Fa_Log_File'), isFalse);
      expect(scrubed.containsKey('FA_LOG_FILE'), isFalse);
      expect(scrubed['KEEP'], '1');
    });
  });

  group('FaBootEnvScrubber.ambientValues', () {
    test('collects the parent ambient values under canonical names', () {
      const scrubber = FaBootEnvScrubber();
      final values = scrubber.ambientValues({
        'FA_LOG_FILE': '/parent/trace.log',
        sessionIdEnvVar: 'sess-1',
      });

      expect(values, {'FA_LOG_FILE': '/parent/trace.log'});
    });

    test('omits targets absent from the ambient map', () {
      const scrubber = FaBootEnvScrubber();
      expect(scrubber.ambientValues({'PATH': '/bin'}), isEmpty);
    });

    test('caseInsensitive mode maps variants to the canonical name', () {
      const scrubber = FaBootEnvScrubber(caseInsensitive: true);
      final values = scrubber.ambientValues({'Fa_Log_File': '/windows.log'});

      expect(values, {'FA_LOG_FILE': '/windows.log'});
    });
  });
}
