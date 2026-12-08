#!/usr/bin/env perl
# Busca secretos y datos personales en lo que se va a subir. Qué busca y qué no: docs/control-de-cambios.md#control-de-secretos
# Lo llaman las tres capas: el hook de Git (antes de cada commit), el hook de Claude Code y la comprobación «Secretos» de GitHub.
# Uso:  perl secretos.pl --preparado [--sin-preparar]    lo preparado con git add (y, con la segunda opción, lo demás sin preparar)
#       perl secretos.pl --hasta REF [--desde REF]       cada commit de desde..hasta, uno a uno (sin --desde, todo el historial de REF)
#       perl secretos.pl --todo                          todo el historial de todas las ramas (la revisión inicial)
#       perl secretos.pl --sin-subir REF...              los commits de esas ramas o commits que aún no están en ningún remoto
#       perl secretos.pl --antes-de-subir                lo que se va a subir, con las líneas que Git da al hook pre-push
# Sale con 0 si no hay nada, 1 si encuentra algo y 2 si no puede comprobarlo (falta Gitleaks, excepciones mal escritas, fallo de git).
# Nunca escribe un valor completo: sale tapado, como «ghp_…Wx».
use strict;
use warnings;
use utf8;
use File::Temp qw(tempdir);
use Getopt::Long;
use JSON::PP;
binmode STDOUT, ':encoding(UTF-8)';
binmode STDERR, ':encoding(UTF-8)';

my $GUIA = 'https://github.com/Kuantoapp/kuanto/blob/main/docs/instalar-control-de-secretos.md';
my $EXCEPCIONES = '.gitleaks.toml';
my $LETRAS = 'TRWAGMYFPDXBNJZSQVHLCKE';

my ($preparado, $sin_preparar, $desde, $hasta, $todo, $sin_subir, $antes_de_subir);
GetOptions('preparado' => \$preparado, 'sin-preparar' => \$sin_preparar, 'desde=s' => \$desde, 'hasta=s' => \$hasta, 'todo' => \$todo,
    'sin-subir' => \$sin_subir, 'antes-de-subir' => \$antes_de_subir)
    && (!!$preparado + !!defined($hasta) + !!$todo + !!$sin_subir + !!$antes_de_subir) == 1
    or salir(2, "Uso: perl secretos.pl --preparado [--sin-preparar] | --hasta REF [--desde REF] | --todo | --sin-subir REF... | --antes-de-subir\n");

sub salir { print $_[1]; exit $_[0] }    # todo por la salida normal: los hooks la recogen entera

# Salida de una orden sin pasar por la terminal; undef si falla. En bytes: los nombres de archivo se decodifican al leer.
sub ejecutar {
    open my $fh, '-|:raw', @_ or return undef;
    local $/;
    my $salida = <$fh> // '';
    close $fh or return undef;
    return $salida;
}
sub git { my $s = ejecutar('git', @_); salir(2, "No se puede comprobar: ha fallado «git @_».\n") unless defined $s; $s }

sub tapar {
    my ($v) = @_;
    $v =~ s/\s+/ /g;
    my $n = length $v;
    return $n >= 20 ? substr($v, 0, 4) . '…' . substr($v, -2) : $n >= 8 ? substr($v, 0, 1) . '…' . substr($v, -1) : '…';
}

# --- Excepciones: un solo archivo, .gitleaks.toml, en la raíz. Se aceptan solo [extend] useDefault = true y bloques
# [[allowlists]] con description (el motivo), paths, regexes y condition. Así no puede apagar las reglas de Gitleaks.
sub cadenas {
    my ($texto, $donde) = @_;
    my @v;
    while ($texto =~ /\G\s*(?:'''(.*?)'''|'([^'\n]*)')\s*,?/gcs) { push @v, $1 // $2 }
    salir(2, "Excepciones mal escritas en $EXCEPCIONES ($donde): solo listas de textos entre comillas simples ('''...'''), como las lee Gitleaks sin escapes.\n")
        unless (pos($texto) // 0) == length($texto) || $texto =~ /\G\s*$/gc;
    return @v;
}
sub leer_excepciones {
    my ($texto) = @_;
    my (@listas, $extend, $bloque, $actual, $contenido);
    $texto =~ s/\r\n/\n/g;
    my @lineas = split /\n/, $texto;
    my $num = 0;
    while (@lineas) {
        my $l = shift @lineas;
        $num++;
        next if $l =~ /^\s*(?:#.*)?$/;
        $contenido = 1;
        if ($l =~ /^\s*\[extend\]\s*$/) { $bloque = 'extend'; next }
        if ($l =~ /^\s*\[\[allowlists\]\]\s*$/) { $bloque = 'lista'; push @listas, $actual = { paths => [], regexes => [] }; next }
        my ($clave, $valor) = $l =~ /^\s*(\w+)\s*=\s*(.*?)\s*$/
            or salir(2, "Excepciones mal escritas en $EXCEPCIONES: no se entiende la línea $num.\n");
        if ($valor =~ /^\[/) { while (@lineas && $valor !~ /\]\s*(?:#.*)?$/) { $valor .= "\n" . shift @lineas; $num++ } }
        if (($bloque // '') eq 'extend' && $clave eq 'useDefault' && $valor eq 'true') { $extend = 1; next }
        if (($bloque // '') eq 'lista' && $clave eq 'description' && $valor =~ /^(?:"([^"\\]*)"|'([^']*)')$/) { $actual->{motivo} = $1 // $2; next }
        if (($bloque // '') eq 'lista' && $clave eq 'condition' && $valor =~ /^"(AND|OR)"$/) { $actual->{y} = $1 eq 'AND'; next }
        if (($bloque // '') eq 'lista' && $clave =~ /^(paths|regexes)$/ && $valor =~ /^\[(.*)\]\s*(?:#.*)?$/s) {
            push @{ $actual->{$clave} }, cadenas($1, $clave);
            next;
        }
        salir(2, "Excepciones no válidas en $EXCEPCIONES (línea $num): «$clave» no está permitido así. Solo valen [extend] useDefault = true y [[allowlists]] con description, paths, regexes y condition.\n");
    }
    salir(2, "Excepciones no válidas en $EXCEPCIONES: falta «[extend] useDefault = true», sin él Gitleaks dejaría de usar sus reglas.\n")
        if $contenido && !$extend;
    for my $e (@listas) {
        salir(2, "Excepciones no válidas en $EXCEPCIONES: cada entrada lleva su motivo en «description».\n")
            unless ($e->{motivo} // '') =~ /\S/;
        salir(2, "Excepciones no válidas en $EXCEPCIONES: la entrada «$e->{motivo}» no dice qué deja pasar (paths o regexes).\n")
            unless @{ $e->{paths} } || @{ $e->{regexes} };
        for my $r (@{ $e->{paths} }, @{ $e->{regexes} }) {
            salir(2, "Excepciones no válidas en $EXCEPCIONES: expresión que no se entiende en «$e->{motivo}».\n") unless eval { qr/$r/ };
        }
    }
    return @listas;
}
# Como Gitleaks: una entrada deja pasar si encaja la ruta o el valor (con condition = "AND", las dos cosas).
sub exceptuado {
    my ($ex, $archivo, $valor) = @_;
    for my $e (@$ex) {
        my $ruta = grep { $archivo =~ /$_/ } @{ $e->{paths} };
        my $val = grep { $valor =~ /$_/ } @{ $e->{regexes} };
        if ($e->{y}) { return 1 if (!@{ $e->{paths} } || $ruta) && (!@{ $e->{regexes} } || $val) }
        else { return 1 if $ruta || $val }
    }
    return 0;
}

# --- Reglas propias: archivos .env, claves privadas, DNI, NIF de personas y NIE.
sub es_env { my $b = $_[0] =~ s{^.*/}{}r; $b =~ /^\.env(?:\..+)?$/ }

# .env.example solo con variables vacías o con un marcador entre < >.
sub revisar_ejemplo {
    my ($linea) = @_;
    return if $linea =~ /^\s*(?:#.*)?$/;
    my ($valor) = $linea =~ /^\s*(?:export\s+)?[A-Za-z_][A-Za-z0-9_.]*\s*=\s*(.*?)\s*$/ or return $linea;
    $valor =~ s/\s+#.*$//;
    return if $valor =~ /^(["']?)(?:<[^<>]*>)?\1$/;
    return $valor;
}

sub documentos {
    my ($linea) = @_;
    my @h;
    while ($linea =~ /(?<![\w.\/-])(\d{2}\.?\d{3}\.?\d{3})[- ]?([A-Za-z])(?![\w])/g) {
        my ($texto, $num, $l) = ("$1$2", $1, uc $2);
        $num =~ s/\.//g;
        push @h, ['DNI o NIF', $texto] if substr($LETRAS, $num % 23, 1) eq $l;
    }
    while ($linea =~ /(?<![\w.\/-])([XYZxyzKLMklm])-?(\d{7})-?([A-Za-z])(?![\w])/g) {
        my ($texto, $p, $num, $l) = ("$1$2$3", uc $1, $2, uc $3);
        my $base = $p eq 'X' ? 0 : $p eq 'Y' ? 1 : $p eq 'Z' ? 2 : '';    # K, L y M: NIF de personas, solo con los 7 números
        push @h, [($p =~ /[XYZ]/ ? 'NIE' : 'NIF de persona'), $texto] if substr($LETRAS, "$base$num" % 23, 1) eq $l;
    }
    return @h;
}

# Lee un diff con -U0 y devuelve los hallazgos de las reglas propias.
sub revisar_diff {
    my ($diff, $ex) = @_;
    my (@h, $commit, $archivo, $n, %env);
    for my $l (split /\n/, $diff) {
        if ($l =~ /^commit ([0-9a-f]{40})$/) { ($commit, $archivo) = ($1); next }
        if ($l =~ m{^diff --git "?a/.*"? "?b/(.*?)"?$}) {    # la cabecera sale también en archivos vacíos; el nombre seguro, en +++
            ($archivo, $n) = ($1);
            utf8::decode($archivo);
            if (es_env($archivo) && $archivo !~ m{(?:^|/)\.env\.example$}
                && !$env{ ($commit // '') . $archivo }++ && !exceptuado($ex, $archivo, '')) {
                push @h, { tipo => 'archivo .env (no se sube; solo vale .env.example sin valores)', archivo => $archivo, linea => 1, commit => $commit };
            }
            next;
        }
        if (!defined $n && $l =~ m{^\+\+\+ "?b/(.*?)"?$}) { $archivo = $1; utf8::decode($archivo); next }
        if ($l =~ /^@@ -\S+ \+(\d+)/) { $n = $1; next }
        next unless defined $archivo && defined $n && $l =~ s/^\+//;
        utf8::decode($l);
        my @aqui;
        if ($archivo =~ m{(?:^|/)\.env\.example$} and defined(my $v = revisar_ejemplo($l))) {
            push @aqui, ['valor real en .env.example (usa CLAVE= o CLAVE=<marcador>)', $v];
        }
        push @aqui, ['clave privada', $l] if $l =~ /-----BEGIN[ A-Z0-9_-]*PRIVATE KEY/;
        # Un atributo que hace binario un archivo esconde su contenido a Git y a Gitleaks.
        push @aqui, ['atributo que esconde el contenido a la búsqueda (binary, -diff o diff=)', $l]
            if $archivo =~ m{(?:^|/)\.gitattributes$} && $l =~ /(?:^|\s)(?:binary|-diff|diff=\S+)(?:\s|$)/;
        push @aqui, documentos($l);
        for (@aqui) {
            push @h, { tipo => $_->[0], archivo => $archivo, linea => $n, commit => $commit, valor => $_->[1] }
                unless exceptuado($ex, $archivo, $_->[1]);
        }
        $n++;
    }
    return @h;
}

# --- Qué se revisa, desde la raíz del repositorio
my $raiz = git('rev-parse', '--show-toplevel');
$raiz =~ s/\s+$//;
chdir $raiz or salir(2, "No se puede entrar en la raíz del repositorio.\n");
my $tmp = tempdir(CLEANUP => 1);
my @log;
if ($todo) { @log = ('--all') }
elsif ($sin_subir) { @log = (@ARGV, '--not', '--remotes') }
elsif ($antes_de_subir) {
    # pre-push: «ref local, sha local, ref remota, sha remota» por línea. Se revisa lo que no está en ningún remoto ni en lo que había.
    my @suben;
    while (my $l = <STDIN>) {
        my (undef, $local, undef, $remoto) = split ' ', $l;
        next unless defined $local && $local =~ /^[0-9a-f]{40,64}$/ && $local !~ /^0+$/;    # borrar una rama no sube nada
        push @suben, $local;
        push @suben, "^$remoto" if defined $remoto && $remoto !~ /^0+$/ && defined ejecutar('git', 'cat-file', '-e', "$remoto^{commit}");
    }
    exit 0 unless grep { !/^\^/ } @suben;
    @log = (@suben, '--not', '--remotes');
}
elsif (defined $hasta) {
    git('rev-parse', '--verify', '-q', "$hasta^{commit}");
    @log = (defined $desde ? "$desde..$hasta" : $hasta);
}

# Las excepciones se leen de lo que se va a subir: lo preparado, la carpeta o el último commit revisado.
my $toml;
if ($preparado && $sin_preparar) { $toml = -e $EXCEPCIONES ? do { local $/; open my $f, '<:raw', $EXCEPCIONES or salir(2, "No se puede leer $EXCEPCIONES.\n"); <$f> } : '' }
elsif ($preparado) { $toml = git('ls-files', '--', $EXCEPCIONES) =~ /\S/ ? git('show', ":$EXCEPCIONES") : '' }
else {
    my $ref = $todo || $sin_subir || $antes_de_subir ? 'HEAD' : $hasta;
    $toml = git('ls-tree', '--name-only', $ref, '--', $EXCEPCIONES) =~ /\S/ ? git('show', "$ref:$EXCEPCIONES") : '';
}
$toml //= '';
utf8::decode($toml);
my @ex = leer_excepciones($toml);
my $config = "$tmp/config.toml";
open my $c, '>:encoding(UTF-8)', $config or salir(2, "No se puede escribir un archivo temporal.\n");
print $c @ex || $toml =~ /^\s*\[extend\]/m ? $toml : "[extend]\nuseDefault = true\n";    # sin entradas, la de serie
close $c;
mkdir "$tmp/vacio";
@log = ('--text', @log);    # --text: un .gitattributes no puede esconder el contenido

# --- Gitleaks
my $gitleaks = (grep { -x "$_/gitleaks" || -x "$_/gitleaks.exe" } split /[:;]/, $ENV{PATH} // '') ? 'gitleaks' : undef;
salir(2, "Bloqueado: Gitleaks no está instalado y sin él no se pueden buscar claves.\nInstálalo con la guía: $GUIA\n"
    . "  macOS:   brew install gitleaks\n  Windows: descarga gitleaks_*_windows_x64.zip de https://github.com/gitleaks/gitleaks/releases y pon gitleaks.exe en una carpeta del PATH\n")
    unless $gitleaks;

# Prueba de vida: con esta configuración, Gitleaks tiene que detectar un token inventado (se monta por partes para que este
# archivo no lo contenga). Si no, las excepciones han apagado sus reglas por un camino que el lector de arriba no ve.
{
    open my $f, '>:raw', "$tmp/canario.txt" or salir(2, "No se puede escribir un archivo temporal.\n");
    print $f 'clave = "' . 'gh' . 'p_' . join('', map { chr(65 + $_ % 26) . chr(97 + ($_ * 7) % 26) . ($_ % 10) } 0 .. 11) . "\"\n";
    close $f;
    my $r = ejecutar('gitleaks', 'dir', '-c', $config, '--no-banner', '--log-level', 'error', '--exit-code', '0',
        '-f', 'json', '-r', "$tmp/canario.json", "$tmp/canario.txt");
    my $json;
    if (defined $r && open my $g, '<:raw', "$tmp/canario.json") { local $/; $json = <$g> }
    salir(2, "Bloqueado: con las excepciones de $EXCEPCIONES, Gitleaks no detecta un token de prueba. Revisa ese archivo.\n")
        unless $json && $json =~ /github-pat/;
    unlink "$tmp/canario.json", "$tmp/canario.txt";
}

my @comun = ('-c', $config, '-i', "$tmp/vacio", '--ignore-gitleaks-allow', '--no-banner', '--log-level', 'error',
    '--exit-code', '0', '-f', 'json', '-r', "$tmp/informe.json");
my @hallazgos;
my @pasadas = $preparado ? (['--staged'], ($sin_preparar ? ([]) : ())) : ([ "--log-opts=@log" ]);
for my $p (@pasadas) {
    my $r = ejecutar('gitleaks', 'git', ($preparado ? '--pre-commit' : ()), @$p, @comun, '.');
    salir(2, "No se puede comprobar: Gitleaks ha fallado.\n") unless defined $r && -e "$tmp/informe.json";
    my $json = do { local $/; open my $f, '<:raw', "$tmp/informe.json" or salir(2, "No se puede leer el informe de Gitleaks.\n"); <$f> };
    unlink "$tmp/informe.json";    # lleva los valores completos: no se deja
    my $lista = eval { JSON::PP->new->utf8->decode($json || '[]') } // salir(2, "Informe de Gitleaks ilegible.\n");
    push @hallazgos, map { { tipo => "clave o token ($_->{RuleID})", archivo => $_->{File}, linea => $_->{StartLine},
        commit => ($_->{Commit} || undef), valor => $_->{Secret} } } @$lista;
}

# --- Reglas propias sobre el mismo diff
my @diff = ('-c', 'core.quotePath=false');
if ($preparado) {
    push @hallazgos, revisar_diff(git(@diff, 'diff', '--cached', '--text', '-U0', '--no-renames', '--no-ext-diff', '--diff-filter=ACMRT'), \@ex);
    push @hallazgos, revisar_diff(git(@diff, 'diff', '--text', '-U0', '--no-renames', '--no-ext-diff', '--diff-filter=ACMRT'), \@ex) if $sin_preparar;
} else {
    push @hallazgos, revisar_diff(git(@diff, 'log', '-p', '-U0', '--no-merges', '--no-renames', '--no-ext-diff', '--diff-filter=ACMRT',
        '--format=commit %H', @log, '--'), \@ex);
}

my %visto;
@hallazgos = grep { !$visto{ join "\0", map { $_ // '' } @$_{qw(tipo archivo linea commit)} }++ } @hallazgos;
exit 0 unless @hallazgos;
print "Bloqueado: hay secretos o datos personales en lo que se va a subir.\n";
for my $h (@hallazgos) {
    my $donde = "$h->{archivo}:$h->{linea}" . ($h->{commit} ? ' en el commit ' . substr($h->{commit}, 0, 7) : '');
    print "- $h->{tipo}: $donde" . (defined $h->{valor} ? ", valor " . tapar($h->{valor}) : '') . "\n";
}
print "Quítalo (también de los commits anteriores de la rama) y vuelve a intentarlo. Si es una clave real que ya ha salido, cámbiala en su servicio.\n"
    . "Si es una falsa alarma, añade una excepción con su motivo en $EXCEPCIONES. Cómo: $GUIA\n";
exit 1;
