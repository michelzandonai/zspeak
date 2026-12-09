import Foundation
import Testing
@testable import zspeak

@Suite("PTBRTextNormalizer - ITN de números")
struct PTBRTextNormalizerNumberTests {

    private func itn(_ text: String) -> String {
        PTBRTextNormalizer.normalize(text, options: .init(convertNumbers: true, capitalizeSentences: false))
    }

    // MARK: - Composições multi-palavra (sempre convertem)

    @Test("Composições de dezena e unidade")
    func composicoesDezenaUnidade() {
        #expect(itn("preciso de vinte e três itens") == "preciso de 23 itens")
        #expect(itn("preciso de vinte e três reais") == "preciso de R$ 23")
        #expect(itn("são quarenta e sete arquivos") == "são 47 arquivos")
        #expect(itn("noventa e nove por aí") == "99 por aí")
    }

    @Test("Centenas compostas")
    func centenasCompostas() {
        #expect(itn("cento e cinquenta linhas") == "150 linhas")
        #expect(itn("duzentos e trinta e quatro") == "234")
        #expect(itn("quinhentos e um") == "501")
    }

    @Test("Milhares e anos")
    func milharesEAnos() {
        #expect(itn("dois mil e vinte e seis") == "2026")
        #expect(itn("mil novecentos e oitenta e quatro") == "1984")
        #expect(itn("porta oito mil e oitenta") == "porta 8080")
        #expect(itn("mil e quinhentos metros") == "1500 metros")
        #expect(itn("dois mil duzentos") == "2200")
        #expect(itn("dois mil e cem") == "2100")
        #expect(itn("trezentos e cinquenta mil") == "350000")
    }

    @Test("Milhões e bilhões exatos usam forma mista")
    func milhoesFormaMista() {
        #expect(itn("um milhão de usuários") == "1 milhão de usuários")
        #expect(itn("dois milhões de linhas") == "2 milhões de linhas")
        #expect(itn("três bilhões de tokens") == "3 bilhões de tokens")
        // Não-exato vai para dígitos
        #expect(itn("um milhão e duzentos mil") == "1200000")
    }

    // MARK: - Palavra única: só números "fortes"

    @Test("Teens e dezenas isoladas convertem")
    func teensEDezenasConvertem() {
        #expect(itn("tenho dez minutos") == "tenho 10 minutos")
        #expect(itn("faltam quinze dias") == "faltam 15 dias")
        #expect(itn("uns trinta segundos") == "uns 30 segundos")
    }

    @Test("Centenas exatas isoladas convertem")
    func centenasExatasConvertem() {
        #expect(itn("duzentas pessoas") == "200 pessoas")
        #expect(itn("quinhentos arquivos") == "500 arquivos")
        #expect(itn("quinhentos reais") == "R$ 500")
    }

    @Test("Unidades isoladas NÃO convertem (prosa natural)")
    func unidadesNaoConvertem() {
        #expect(itn("dois amigos chegaram") == "dois amigos chegaram")
        #expect(itn("uma casa bonita") == "uma casa bonita")
        #expect(itn("digitei zero ali") == "digitei zero ali")
        #expect(itn("nove entre dez") == "nove entre 10")
    }

    @Test("cem e mil isolados NÃO convertem (uso retórico)")
    func cemEMilRetoricos() {
        #expect(itn("te falei mil vezes") == "te falei mil vezes")
        #expect(itn("cem por aí") == "cem por aí")
        #expect(itn("milhão de coisas") == "milhão de coisas")
    }

    // MARK: - Composições inválidas ficam intactas

    @Test("'e' entre números independentes não compõe")
    func eNaoCompoeNumerosIndependentes() {
        #expect(itn("entre um e dois segundos") == "entre um e dois segundos")
        #expect(itn("capítulos um e dois") == "capítulos um e dois")
        // Horário coloquial: unidade + e + dezena não compõe
        #expect(itn("às duas e vinte") == "às duas e 20")
    }

    @Test("Pontuação quebra o span")
    func pontuacaoQuebraSpan() {
        #expect(itn("vinte, e três") == "20, e três")
    }

    @Test("'cento' pendurado não é número")
    func centoPenduradoNaoConverte() {
        #expect(itn("por cento aqui não é número") == "por cento aqui não é número")
    }

    // MARK: - Contextos que destravam palavras fracas

    @Test("Percentuais")
    func percentuais() {
        #expect(itn("aumentou dez por cento") == "aumentou 10%")
        #expect(itn("cem por cento de certeza") == "100% de certeza")
        #expect(itn("cinco por cento de juros") == "5% de juros")
        #expect(itn("caiu vinte e cinco por cento") == "caiu 25%")
        // ASR já emitiu dígitos
        #expect(itn("uns 50 por cento") == "uns 50%")
    }

    @Test("Decimais com vírgula")
    func decimais() {
        #expect(itn("três vírgula quatorze") == "3,14")
        #expect(itn("um vírgula cinco segundos") == "1,5 segundos")
        #expect(itn("zero vírgula oito") == "0,8")
        #expect(itn("três vírgula zero cinco") == "3,05")
        // Sem acento (ASR pode variar)
        #expect(itn("dois virgula sete") == "2,7")
    }

    @Test("Dia de mês")
    func diaDeMes() {
        #expect(itn("três de julho de dois mil e vinte e seis") == "3 de julho de 2026")
        #expect(itn("cinco de janeiro") == "5 de janeiro")
        // Fora de contexto de data, unidade continua intacta
        #expect(itn("cinco de nós") == "cinco de nós")
    }

    @Test("Preserva zeros e precisão dos dígitos, percentuais decimais e artigos")
    func fidelityRegressionCorpus() {
        for row in TextPostProcessingRegressionCorpus.numbers {
            #expect(itn(row.input) == row.expected, "\(row.name)")
            #expect(itn(row.expected) == row.expected, "\(row.name): idempotência")
        }
        #expect(itn("05 vírgula 007 por cento") == "05,007%")
        #expect(itn("três vírgula zero 05") == "3,005")
        #expect(itn("vinte e uma vezes") == "21 vezes")
        #expect(itn("dois mil e um arquivos") == "2001 arquivos")
        #expect(itn("foram dois mil uma vez") == "foram 2000 uma vez")
    }

    // MARK: - Robustez

    @Test("Texto sem números fica idêntico")
    func textoSemNumeros() {
        let text = "faz o commit e sobe o deploy pro kubernetes, por favor."
        #expect(itn(text) == text)
    }

    @Test("Idempotência: normalizar duas vezes não muda o resultado")
    func idempotencia() {
        let once = itn("aumentou vinte e cinco por cento em dois mil e vinte e seis")
        #expect(itn(once) == once)
    }

    @Test("Case-insensitive no início de frase")
    func caseInsensitive() {
        #expect(itn("Vinte e três arquivos") == "23 arquivos")
    }

    @Test("Preserva espaçamento e pontuação ao redor")
    func preservaEntorno() {
        #expect(itn("total: vinte e três!") == "total: 23!")
        #expect(itn("(cento e dez)") == "(110)")
    }

    @Test("Portas válidas perdem o agrupador somente no contexto de rede")
    func ungroupNetworkPorts() {
        #expect(itn("A porta do servidor é 8.080.") == "A porta do servidor é 8080.")
        #expect(itn("use a porta TCP: 65.535") == "use a porta TCP: 65535")
        #expect(itn("a porta UDP é 65.536") == "a porta UDP é 65.536")
        #expect(itn("IP e porta 8.080.1:443") == "IP e porta 8.080.1:443")
        #expect(itn("o total foi 8.080 reais; a versão é 8.080") == "o total foi 8.080 reais; a versão é 8.080")
        #expect(itn("o preço da porta é 8.080 reais") == "o preço da porta é 8.080 reais")
        #expect(itn("porta 08.080") == "porta 08.080")
    }

    @Test("URLs, caminhos, flags e código preservam os caracteres originais")
    func preserveTechnicalLiterals() {
        #expect(itn("git checkout release/vinte") == "git checkout release/vinte")
        #expect(itn("acesse https://vinte.exemplo.com/status?key=cinquenta e espere cinco minutos") ==
                "acesse https://vinte.exemplo.com/status?key=cinquenta e espere cinco minutos")
        #expect(itn("exporte porta_vinte=vinte e rode --vinte ./trinta/vinte.sql") ==
                "exporte porta_vinte=vinte e rode --vinte ./trinta/vinte.sql")
        #expect(itn("execute `porta 8.080` e espere vinte segundos") == "execute `porta 8.080` e espere 20 segundos")
        #expect(itn("antes ```sh\ngit checkout vinte\n``` espere trinta segundos") ==
                "antes ```sh\ngit checkout vinte\n``` espere 30 segundos")
    }

    // MARK: - ITN ancorado por contexto (versões, portas/códigos, moeda)

    @Test("Versões com 'ponto' convertem de forma conservadora")
    func spokenVersions() {
        #expect(itn("um ponto zero ponto sete") == "1.0.7")
        #expect(itn("versão um ponto zero ponto noventa e seis") == "versão 1.0.96")
        #expect(itn("versão dois ponto cinco") == "versão 2.5")
        #expect(itn("swift seis ponto um") == "swift 6.1")
        // Prosa natural com "ponto" permanece intacta
        #expect(itn("esse é um ponto importante") == "esse é um ponto importante")
    }

    @Test("Portas e códigos dígito-a-dígito ancorados por contexto")
    func digitByDigitPortsAndCodes() {
        #expect(itn("porta oito zero oito zero") == "porta 8080")
        #expect(itn("erro quatro zero quatro") == "erro 404")
        #expect(itn("status dois zero zero") == "status 200")
        #expect(itn("código cinco zero dois") == "código 502")
        #expect(itn("porta três zero zero zero") == "porta 3000")
        #expect(itn("porta oito zero") == "porta 80")
    }

    @Test("Valores com moeda (reais) convertem de forma conservadora sem afetar adjetivo 'real'")
    func spokenCurrency() {
        #expect(itn("cinco reais") == "R$ 5")
        #expect(itn("um real") == "R$ 1")
        #expect(itn("dois reais") == "R$ 2")
        #expect(itn("cem reais") == "R$ 100")
        #expect(itn("cinco reais e cinquenta centavos") == "R$ 5,50")
        #expect(itn("um real e cinco centavos") == "R$ 1,05")
        // Idempotência
        #expect(itn("R$ 5") == "R$ 5")
        #expect(itn("R$ 5,50") == "R$ 5,50")
        // Adjetivo "real" não pode virar moeda
        #expect(itn("uma real necessidade") == "uma real necessidade")
        #expect(itn("um real problema") == "um real problema")
    }
}

@Suite("PTBRTextNormalizer - limpeza determinística instantânea")
struct PTBRTextNormalizerCleanupTests {

    private func clean(_ text: String) -> String {
        PTBRTextNormalizer.normalize(text, options: .init(convertNumbers: false, capitalizeSentences: false))
    }

    @Test("Remove gaguejos literais e pontos espúrios")
    func removesLiteralStutters() {
        #expect(clean("A A gente precisa testar") == "A gente precisa testar")
        #expect(clean("depende de de fato funcionar") == "depende de fato funcionar")
        #expect(clean("veio do do servidor") == "veio do servidor")
        #expect(clean("serve para para validar") == "serve para validar")
        #expect(clean("estava nos nos logs") == "estava nos logs")
        #expect(clean("para o. O sistema subir") == "para o sistema subir")
        #expect(clean("estava no. No. arquivo") == "estava no arquivo")
    }

    @Test("Corrige pontuação malformada preservando reticências")
    func fixesMalformedPunctuation() {
        #expect(clean("isso funciona.?") == "isso funciona?")
        #expect(clean("será?.") == "será?")
        #expect(clean("ótimo.. vamos lá") == "ótimo. vamos lá")
        #expect(clean("espera... vou conferir") == "espera... vou conferir")
    }

    @Test("Corrige siglas curtas ancoradas por contexto PT-BR")
    func fixesAnchoredShortAcronyms() {
        #expect(clean("chamar a PI de pagamentos") == "chamar a API de pagamentos")
        #expect(clean("erro na PI local") == "erro na API local")
        #expect(clean("integrar VMCP no agente") == "integrar via MCP no agente")
        #expect(clean("melhorar a parte de A do produto") == "melhorar a parte de IA do produto")
        #expect(clean("central de A rodando local") == "central de IA rodando local")
        // Não interfere em português legítimo ou literais técnicos
        #expect(clean("parte de a gente testar") == "parte de a gente testar")
        #expect(clean("o pi vale 3,14") == "o pi vale 3,14")
        #expect(clean("rode `a PI` e `de de`") == "rode `a PI` e `de de`")
    }
}

@Suite("PTBRTextNormalizer - capitalização de frases")
struct PTBRTextNormalizerCapitalizationTests {

    private func cap(_ text: String) -> String {
        PTBRTextNormalizer.normalize(text, options: .init(convertNumbers: false, capitalizeSentences: true))
    }

    @Test("Capitaliza início do texto e após pontuação final")
    func capitalizaFrases() {
        #expect(cap("olá mundo. tudo bem? sim! ótimo") == "Olá mundo. Tudo bem? Sim! Ótimo")
    }

    @Test("Quebra de linha inicia frase nova")
    func quebraDeLinha() {
        #expect(cap("primeira linha\nsegunda linha") == "Primeira linha\nSegunda linha")
    }

    @Test("Não mexe em pontos internos (URLs, versões)")
    func naoMexeEmPontosInternos() {
        #expect(cap("veja o site.com agora") == "Veja o site.com agora")
        #expect(cap("versão 1.5 saiu") == "Versão 1.5 saiu")
        #expect(cap("https://vinte.exemplo.com. depois eu confiro") == "https://vinte.exemplo.com. Depois eu confiro")
        #expect(cap("release/vinte é o nome") == "release/vinte é o nome")
    }

    @Test("Texto já capitalizado fica idêntico")
    func jaCapitalizado() {
        let text = "Primeira frase. Segunda frase."
        #expect(cap(text) == text)
    }

    @Test("Capitalização desligada não toca o texto")
    func desligadaNaoToca() {
        let text = "git status. npm install"
        let result = PTBRTextNormalizer.normalize(
            text,
            options: .init(convertNumbers: false, capitalizeSentences: false)
        )
        #expect(result == text)
    }

    @Test("Protege tokens mixed-case e termos lowercase conhecidos ou informados")
    func protegeMixedCaseELowercase() {
        #expect(cap("macOS é rápido. iPhone sincroniza. topP ajusta.") == "macOS é rápido. iPhone sincroniza. topP ajusta.")
        #expect(cap("zspeak roda local. xcodebuild compila.") == "zspeak roda local. xcodebuild compila.")
        let custom = PTBRTextNormalizer.normalize(
            "minhaCLI executa. git pull atualiza.",
            options: .init(
                convertNumbers: false,
                capitalizeSentences: true,
                protectedTokens: ["minhaCLI", "git pull"]
            )
        )
        #expect(custom == "minhaCLI executa. git pull atualiza.")
    }
}

@Suite("TextNormalizationSettings")
struct TextNormalizationSettingsTests {

    @Test("Habilitado por default; chave desliga")
    func toggle() {
        let isolated = TestUserDefaults(prefix: "zspeak-itn-tests")
        defer { isolated.cleanup() }
        let defaults = isolated.defaults

        #expect(TextNormalizationSettings.isEnabled(defaults) == true)
        defaults.set(false, forKey: TextNormalizationSettings.enabledKey)
        #expect(TextNormalizationSettings.isEnabled(defaults) == false)
    }
}
