# MaGoPerformance

Aplicativo WinUI 3 local para aplicar ajustes de desempenho no Windows com
backup transacional e restauração exata do estado anterior.

## Limite importante

Uma página web não pode alterar o Registro, o plano de energia ou drivers do
computador visitante. O executável precisa ser baixado e aberto localmente em
cada PC Windows. Ele pede autorização administrativa apenas ao aplicar ou
restaurar.

## Perfis

- **Recomendado:** memória, pagefile, Prefetch, pesquisa, Game Mode e TRIM.
- **Desempenho máximo — tomada:** duplica o plano atual e cria um plano MaGo
  separado para CPU, USB, PCIe e armazenamento na alimentação AC. Nenhum
  processador lógico fica estacionado enquanto estiver na tomada.
- **Interface, entrada e jogos:** animações, mouse, acessibilidade, Game DVR e
  prioridades MMCSS.
- **Compatibilidade e experimental:** MPO, HDCP NVIDIA, TCP/NIC, NDU,
  Boot Trace, bloqueio de apps em segundo plano, `GPU_SCHEDULER_MODE` e
  agrupamento `svchost`. Desmarcado por padrão.
- **Manutenção:** `defrag /O` e reinício do Explorer. Desmarcado e sem rollback
  físico para a otimização já executada.

## Backup e restauração

Antes da aplicação, o worker registra em
`%ProgramData%\MaGoPerformance\Backups`:

- existência, tipo e conteúdo anterior de cada valor do Registro;
- SID do usuário que iniciou a interface, evitando aplicar HKCU no perfil da
  credencial usada no UAC;
- estado do MMAgent e pagefile automático;
- plano de energia anterior e o plano MaGo criado;
- interfaces e propriedades de rede realmente encontradas.

“Restaurar último backup” significa voltar ao estado real anterior daquele
computador. O app não usa valores genéricos como se fossem o padrão de todos os
fabricantes e versões do Windows.

## Build e publicação

```powershell
dotnet build .\MaGoPerformance.csproj -c Debug -p:Platform=x64
dotnet publish .\MaGoPerformance.csproj -c Release -r win-x64 --self-contained true
dotnet publish .\MaGoPerformance.csproj -c Release -r win-arm64 --self-contained true
```

O projeto é desempacotado e self-contained. A publicação single-file extrai os
componentes WinUI necessários em uma pasta temporária no primeiro uso.
