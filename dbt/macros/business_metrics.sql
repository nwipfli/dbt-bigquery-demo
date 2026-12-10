{% macro calculate_margin_percentage(price_col, cost_col) -%}
    round(safe_divide({{ price_col }} - {{ cost_col }}, {{ price_col }}) * 100, 2)
{%- endmacro %}

{% macro classify_customer_tier(net_spend_expr, orders_count_expr) -%}
    case
        when {{ net_spend_expr }} >= 500 then 'VIP'
        when {{ net_spend_expr }} >= 150 then 'Regular'
        when {{ orders_count_expr }} > 0 then 'Occasional'
        else 'Prospect'
    end
{%- endmacro %}
