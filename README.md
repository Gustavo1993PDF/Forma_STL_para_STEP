# Forma — Conversor STL para STEP

Aplicativo para Windows que converte malhas STL em arquivos STEP com reconstrução de superfícies analíticas quando a geometria permite.

## Como usar

1. Baixe ou clone este repositório e extraia os arquivos, se necessário.
2. No Windows 10/11, execute `Iniciar_Conversor.bat`.
3. Escolha um arquivo STL, selecione a unidade e clique em **Converter para STEP**.

A interface e o servidor funcionam localmente em `127.0.0.1`. Os arquivos STL não são enviados para a internet. O resultado é salvo no computador.

## Conteúdo

- `index.html`: interface do conversor e visualizador 3D.
- `Servidor_Local.ps1`: servidor local e integração com o motor.
- `engine/`: executável `stl2step` e bibliotecas necessárias.
- `LEIA-ME.txt`: descrição detalhada, recursos e limites.
- `VALIDACAO.txt`: resultados de validação do pacote.

Consulte `LEIA-ME.txt` antes de usar para conferir os limites e as licenças de redistribuição.
