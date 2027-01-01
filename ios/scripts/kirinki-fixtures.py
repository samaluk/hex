"""Generate original synthetic test turns locally. No recorded voices or weights in Git."""
import re
import json
import pathlib
import array
import subprocess
import sys
import tempfile
import wave

english = [
    "Please ask Maria to bring the blue folder to the station before the last train leaves tonight.",
    "The meeting starts at nine and we need twelve copies of the new schedule.",
    "Can you call Daniel and confirm the address before we leave the office this afternoon?",
    "I wrote the number twice, but the second line is still hard to read.",
    "After the rain stopped we walked along the river until we found the old wooden bridge.",
    "Wait, wait, I forgot to put the keys on the kitchen table.",
    "On Friday morning the team will review the final report and send a copy to Victoria.",
    "Please remember to close the window and turn off the lights before you go.",
    "We should leave early because the road near the school is closed today.",
    "Have you seen the red notebook that I left beside the coffee machine?",
    "Our flight to Madrid leaves at seven on Monday morning.",
    "Send me the updated tickets and keep the original receipt.",
]
spanish = [
    "Por favor dile a María que lleve la carpeta azul a la estación antes de que salga el último tren.",
    "La reunión empieza a las nueve y necesitamos doce copias del nuevo horario.",
    "¿Puedes llamar a Daniel para confirmar la dirección antes de que salgamos de la oficina esta tarde?",
    "Escribí el número dos veces, pero la segunda línea todavía es difícil de leer.",
    "Cuando dejó de llover caminamos junto al río hasta encontrar el viejo puente de madera.",
    "Espera, espera, olvidé dejar las llaves sobre la mesa de la cocina.",
    "El viernes por la mañana vamos a revisar el informe final y enviar una copia a Victoria.",
    "Recuerda cerrar la ventana y apagar las luces antes de salir.",
    "Es mejor salir temprano porque la calle de la escuela está cerrada hoy.",
    "¿Has visto el cuaderno rojo que dejé junto a la cafetera?",
    "Nuestro vuelo a Madrid sale el lunes a las siete de la mañana.",
    "Envíame los billetes nuevos y guarda el recibo original.",
]


def render(path, voice, line, rate):
    subprocess.run(["say", "-v", voice, "-r", str(rate), "-o", str(path),
                    "--data-format=LEI16@16000", line], check=True)
    with wave.open(str(path)) as src:
        assert src.getparams()[:3] == (1, 2, 16000)
        pcm = array.array('h', src.readframes(src.getnframes()))
        end = next(i for i in range(len(pcm)-1, 0, -1) if abs(pcm[i]) > 60)
        return pcm[:end+800].tobytes()


def add_edges(root, refs):
    # Keep the duration and words, but stop within 50 ms of the last speech
    # sample. A slow final prediction must not be hidden by trailing silence.
    for name in ('mixed60', 'mixed120', 'en60', 'es60'):
        with wave.open(str(root / (name + '.wav'))) as src:
            samples = array.array('h', src.readframes(src.getnframes()))
        end = next(i for i in range(len(samples) - 1, 0, -1) if abs(samples[i]) > 60) + 800
        with wave.open(str(root / ('edge' + name + '.wav')), 'wb') as dst:
            dst.setparams((1, 2, 16000, 0, 'NONE', ''))
            dst.writeframes((samples[end:] + samples[:end]).tobytes())
        refs['edge' + name] = refs[name]
    with wave.open(str(root / 'quiet.wav'), 'wb') as dst:
        dst.setparams((1, 2, 16000, 0, 'NONE', ''))
        dst.writeframes(bytes(8 * 16000 * 2))
    refs['quiet'] = ''


def generate(root, edges=False):
    root.mkdir(parents=True, exist_ok=True)
    refs = {}
    with tempfile.TemporaryDirectory() as tmp:
        voices = {}
        for key, voice, lines in [('en', 'Samantha', english), ('es', 'Mónica', spanish)]:
            voices[key] = [(line, render(pathlib.Path(tmp) / f'{key}{i}.wav', voice, line, 165))
                           for i, line in enumerate(lines)]
        # One sentence with a mid-clause switch, and a continuous utterance
        # with no added pauses to exercise overlap rather than sentence breaks.
        for name, phrases in {
            'switch': [('Mónica', 'Por favor revisa el informe'),
                       ('Samantha', 'before the meeting tomorrow morning'),
                       ('Mónica', 'y envía una copia a Daniel'),
                       ('Samantha', 'as soon as the train arrives.')],
            'flow': [('Samantha', ' '.join(line.rstrip('.?') for line in english[:7]))],
        }.items():
            with wave.open(str(root / (name + '.wav')), 'wb') as dst:
                dst.setparams((1, 2, 16000, 0, 'NONE', ''))
                for i, (voice, phrase) in enumerate(phrases):
                    dst.writeframes(render(pathlib.Path(tmp) / f'{name}{i}.wav', voice, phrase, 165))
            refs[name] = ' '.join(line for _, line in phrases)
        voices['mixed'] = [voices['es' if i % 2 == 0 else 'en'][i] for i in range(12)]
        for key, clips in voices.items():
            for seconds in (15, 30, 60, 120):
                parts = (clips * 2)[:seconds // 5]
                gap, remainder = divmod(seconds * 16000 - sum(len(p)//2 for _, p in parts), len(parts))
                assert gap >= 0, (key, seconds, gap)
                name = f'{key}{seconds}'
                with wave.open(str(root / (name + '.wav')), 'wb') as dst:
                    dst.setparams((1, 2, 16000, 0, 'NONE', ''))
                    for i, (_, pcm) in enumerate(parts):
                        pause = (0, gap, 2 * gap)[i % 3]
                        dst.writeframes(pcm + b'\0\0' * (pause + (i < remainder)))
                refs[name] = ' '.join(line for line, _ in parts)
                print(name, gap / 16000)
    if edges:
        add_edges(root, refs)
    (root / 'references.json').write_text(json.dumps(refs, ensure_ascii=False, indent=2))


def words(text):
    digits = dict(nine='9', nueve='9', twelve='12', doce='12', seven='7', siete='7', two='2', dos='2')
    return [digits.get(word, word) for word in re.findall(r'\w+', text.lower())]


def edits(expected, actual):
    row = list(range(len(actual) + 1))
    for i, word in enumerate(expected, 1):
        current = [i]
        for j, found in enumerate(actual, 1):
            current.append(min(current[-1] + 1, row[j] + 1, row[j-1] + (word != found)))
        row = current
    return row[-1]


def score(root):
    refs = json.loads((root / 'references.json').read_text())
    names = {'maria', 'maría', 'daniel', 'victoria', 'madrid'}
    for name, reference in refs.items():
        text = (root / (name + '.txt')).read_text()
        expected, actual = words(reference), words(text)
        count = edits(expected, actual)
        if not expected:
            print(f'{name}: {count} inserted words')
            continue
        print(f'{name}: {count}/{len(expected)} edits ({100*count/len(expected):.2f}% WER)', end='')
        for label, a, b in [
            ('punctuation', re.findall(r'[.,!?¿¡]', reference), re.findall(r'[.,!?¿¡]', text)),
            ('names', list(filter(names.__contains__, expected)), list(filter(names.__contains__, actual))),
            ('numbers', list(filter(str.isdigit, expected)), list(filter(str.isdigit, actual))),
        ]:
            print(f' {label}={edits(a, b)}/{len(a)}', end='')
        print()


if __name__ == '__main__':
    root = pathlib.Path(sys.argv[1])
    if '--score' in sys.argv:
        score(root)
    else:
        generate(root, edges='--edges' in sys.argv)
